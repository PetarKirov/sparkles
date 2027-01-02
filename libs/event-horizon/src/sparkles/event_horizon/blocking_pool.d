/**
The scheduler-integrated pool for blocking host calls (SPEC §13.8, PLAN M19
item 4): the one place a fiber may run something the completion backend
cannot express — a `waitpid` fallback, a cgroup walk, a `ppoll` on a cgroup
event fd — without ever blocking the scheduler thread.

Submission parks the calling fiber; a persistent worker thread performs the
call; completion re-enters the owning scheduler through its own
blocking-completion inbox plus `Waker` (`sched.d`), and the drain wakes the
caller. The job lives on the caller's parked frame for its whole life, so a
pending job implies a parked (live) fiber — the ordinary lifetime proof.

Two lanes:

$(UL
    $(LI the $(B public lane) (`run`): bounded by `queueCapacity`; saturation
        returns `EAGAIN` immediately — a caller never parks on admission.
        `runWhole`, for a caller with no inline fallback, has no entry
        checkpoint and takes a full queue's $(B overflow) instead: an
        intrusive frame-resident FIFO list, moved into the queue as workers
        take from it, so its caller parks as an accepted one does;)
    $(LI the $(B termination-critical lane) (`runMandatory`, package-only):
        reap and teardown work that must never be refused. An intrusive
        frame-resident list, so admission needs no queue slot; serviced by one
        $(B reserved worker) that takes nothing else, with ordinary workers
        helping only while the public queue is empty (accepted public jobs
        cannot be starved by replenished cleanup work). The guarantee is
        eventual FIFO service under finite, terminating jobs — no numeric
        bound; the aggregate size is the sum of the live fiber slabs of every
        bound scheduler.)
)

Cancellation: the entry checkpoint is the $(B only) cancellation point, and
`runWhole` has none. Once
a job is accepted the caller waits under `protect` until the worker's
completion is delivered — a started blocking call cannot be cancelled, and a
latched interrupt is delivered at the caller's next checkpoint afterwards.

Shutdown refuses new jobs (`EPIPE`), lets workers finish and $(B post) every
accepted job exactly once, then joins them. Delivery to the parked callers
still requires their schedulers to tick, which a scheduler with a parked
`run` caller does while its loop runs: one whose loop returned abnormally
delivers to no one (SPEC §13.8).
*/
module sparkles.event_horizon.blocking_pool;

import core.atomic : atomicLoad;
import core.stdc.errno : EAGAIN, ECANCELED, EDEADLK, EINVAL, EPIPE;
import core.thread.osthread : Thread;
import core.thread.types : ThreadID;

import sparkles.base.hw_caps : hwParallelism;
import sparkles.base.sync : Condition, Mutex;
import sparkles.event_horizon.cause : interruptRequested;
import sparkles.event_horizon.errors : IoError, IoErrorStage, IoResult, OpKind,
    ioErr, ioOk;
import sparkles.event_horizon.sched : BlockingJob, Sched, postBlockingCompletion;
import sparkles.event_horizon.scope_ : protect;

public import sparkles.event_horizon.sched : BlockingCall;

/// A running pool. Non-copyable; owns its worker threads.
struct BlockingPool
{
    @disable this(this);

    /**
    Starts `workers` ordinary workers (0 = `min(4, max(2, hwParallelism/8))`)
    plus the one reserved termination-critical worker, and a public queue
    of `queueCapacity` entries. All-or-nothing: if a thread cannot be
    started, the already-started ones are stopped and joined and the error
    is returned, so a later attempt can retry cleanly.
    */
    static IoResult!void create(out BlockingPool pool, uint workers = 0,
        uint queueCapacity = 64, bool daemon = false) @trusted
    {
        if (queueCapacity == 0)
            return ioErr!void(EINVAL, OpKind.none, IoErrorStage.setup,
                "queueCapacity must be positive");
        if (workers == 0)
        {
            const hw = hwParallelism() / 8;
            workers = hw < 2 ? 2 : (hw > 4 ? 4 : hw);
        }
        pool._public = new BlockingJob*[](queueCapacity);

        // Worker 0 is the reserved lane-only worker.
        foreach (id; 0 .. workers + 1)
        {
            Thread t;
            try
            {
                t = new Thread(id == 0 ? &pool.reservedWorker : &pool.ordinaryWorker);
                t.isDaemon = daemon;
                t.start();
            }
            catch (Throwable)
            {
                pool.stopAndJoin();
                return ioErr!void(EAGAIN, OpKind.none, IoErrorStage.setup,
                    "blocking pool worker thread could not be started");
            }
            pool._threads ~= t;
        }
        return ioOk();
    }

    /**
    Prepares scheduler `s` for completion delivery: marks its Sched-owned
    inbox waker, which `Sched.create` acquired, as the pool's; it takes no
    op slot and cannot fail for want of one (SPEC §13.8). Idempotent per
    scheduler; the pool keeps no scheduler pointer outside an accepted job.
    Supervision calls this $(B before) spawning a child so that a later slab
    saturation cannot block a mandatory reap.
    */
    package IoResult!void prepare(ref Sched s) @trusted
        => s.ensureBlockingInboxWaker();

    /// Runs `call(context)` on a worker; parks the caller until it completes.
    /// `EAGAIN` when the public queue is full, `EPIPE` after `shutdown`,
    /// `ECANCELED` when the caller was already interrupted (entry only).
    /// `@system`: the pool cannot check what `call` does with `context`.
    IoResult!void run(ref Sched s, BlockingCall call, void* context) @system
        => submit(s, call, context, false);

    /**
    Runs `call` whole on a worker, the calling fiber parked until it
    returns, for a caller that has no inline fallback (a serial executor:
    the build graph's store calls). Unlike `run` it has no entry
    checkpoint, so an interrupt never refuses it, and a full public queue
    is no `EAGAIN`: the job joins the queue's overflow, an intrusive FIFO
    list on the parked callers' frames, and moves into the queue as workers
    take jobs from it. The caller waits as an accepted caller does, never
    polling, so neither an interrupt nor a full ring can make it spin
    (codex review 24; SPEC §13.8). It fails only when the pool is shut
    down, or when the fiber holds a pinning lock and so cannot park, both
    before the job is published.
    */
    IoResult!void runWhole(ref Sched s, BlockingCall call, void* context) @system
        => submit(s, call, context, false, checkpoint: false, overflow: true);

    /// The termination-critical lane: never `EAGAIN` (intrusive, frame-
    /// resident admission), reserved-worker serviced. Reap/teardown only.
    package IoResult!void runMandatory(ref Sched s, BlockingCall call,
        void* context) @system
        => submit(s, call, context, true);

    /// Refuses new jobs, finishes and posts every accepted one, joins the
    /// workers. Bound schedulers must keep ticking to deliver those posts.
    IoResult!void shutdown() @trusted
    {
        stopAndJoin();
        return ioOk();
    }

    /// `true` once `shutdown` ran.
    bool closed() const @safe pure nothrow @nogc => _closing;

private:
    // `overflow`: a full public queue takes the job into its overflow
    // instead of refusing it (`runWhole`).
    IoResult!void submit(ref Sched s, BlockingCall call, void* context,
        bool mandatory, bool checkpoint = true, bool overflow = false) @system
    {
        import sparkles.base.sync.parker : pins;

        auto waiter = s.currentContext();
        // The entry checkpoint: the ONLY cancellation point (SPEC §13.8).
        if (checkpoint && interruptRequested(*waiter))
            return ioErr!void(ECANCELED, OpKind.none, IoErrorStage.submit,
                "blocking call not started: caller interrupted");
        // A fiber that cannot park (it holds a pinning lock, SYK9) is refused
        // before its job, which lives in its frame, is published: once
        // queued, the frame must outlive the job (codex review 22).
        if (pins() != 0)
            return ioErr!void(EDEADLK, OpKind.none, IoErrorStage.submit,
                "blocking call not started: the caller holds a pinning lock and cannot park");
        auto prepared = prepare(s);
        if (prepared.hasError)
            return prepared;

        BlockingJob job;
        job.call = call;
        job.context = context;
        job.owner = &s;
        job.waiter = waiter;
        job.waker = s.blockingWaker;

        {
            auto guard = _mutex.guard();
            if (_closing)
                return ioErr!void(EPIPE, OpKind.none, IoErrorStage.submit,
                    "blocking pool shut down");
            if (mandatory)
            {
                job.next = null;
                if (_mandatoryTail is null)
                    _mandatoryHead = &job;
                else
                    _mandatoryTail.next = &job;
                _mandatoryTail = &job;
                ++_mandatoryCount;
                // The reserved worker first; an idle ordinary worker helps
                // only while the public queue is empty (checked on wake).
                _mandatoryCond.notifyOne();
                if (_idleOrdinary > 0)
                    _publicCond.notifyOne();
            }
            else if (_publicCount == _public.length)
            {
                if (!overflow)
                    return ioErr!void(EAGAIN, OpKind.none, IoErrorStage.submit,
                        "blocking pool queue full");
                // The overflow: behind every job queued before it, moved into
                // the queue as workers take from it (`popPublic`).
                job.next = null;
                if (_overflowTail is null)
                    _overflowHead = &job;
                else
                    _overflowTail.next = &job;
                _overflowTail = &job;
                if (_idleOrdinary > 0)
                    _publicCond.notifyOne();
            }
            else
            {
                _public[(_publicHead + _publicCount) % _public.length] = &job;
                ++_publicCount;
                if (_idleOrdinary > 0)
                    _publicCond.notifyOne();
            }
        }

        // Accepted: uncancellable until the completion is delivered. The
        // drain sets `done` before waking, so a spurious wake re-parks.
        protect!(() {
            while (!atomicLoad(job.done))
                s.park();
            return 0;
        })(s);
        return ioOk();
    }

    /// Pops the oldest public job, and moves the overflow's oldest into the
    /// slot it freed; null when empty. Caller holds the lock. The overflow
    /// is not empty only while the queue is full, so no job is left in it.
    BlockingJob* popPublic() @safe nothrow @nogc
    {
        if (_publicCount == 0)
            return null;
        auto job = _public[_publicHead];
        _public[_publicHead] = null;
        _publicHead = (_publicHead + 1) % _public.length;
        --_publicCount;
        if (auto next = _overflowHead)
        {
            _overflowHead = next.next;
            if (_overflowHead is null)
                _overflowTail = null;
            next.next = null;
            _public[(_publicHead + _publicCount) % _public.length] = next;
            ++_publicCount;
        }
        return job;
    }

    /// Pops the oldest mandatory job; null when empty. Caller holds the lock.
    BlockingJob* popMandatory() @safe nothrow @nogc
    {
        auto job = _mandatoryHead;
        if (job is null)
            return null;
        _mandatoryHead = job.next;
        if (_mandatoryHead is null)
            _mandatoryTail = null;
        job.next = null;
        --_mandatoryCount;
        return job;
    }

    static void execute(BlockingJob* job) nothrow
    {
        job.call(job.context);
        postBlockingCompletion(job);
    }

    /// Ordinary worker: public lane first; mandatory only while the public
    /// queue is empty — the fairness rule.
    void ordinaryWorker()
    {
        for (;;)
        {
            BlockingJob* job;
            {
                auto guard = _mutex.guard();
                for (;;)
                {
                    job = popPublic();
                    if (job is null)
                        job = popMandatory();
                    if (job !is null)
                        break;
                    if (_closing)
                        return;
                    ++_idleOrdinary;
                    _publicCond.wait(guard);
                    --_idleOrdinary;
                }
            }
            execute(job);
        }
    }

    /// The reserved worker: the termination-critical lane only, so a slow
    /// public job can never delay a reap behind it.
    void reservedWorker()
    {
        for (;;)
        {
            BlockingJob* job;
            {
                auto guard = _mutex.guard();
                for (;;)
                {
                    job = popMandatory();
                    if (job !is null)
                        break;
                    if (_closing)
                        return;
                    _mandatoryCond.wait(guard);
                }
            }
            execute(job);
        }
    }

    void stopAndJoin() @trusted
    {
        {
            auto guard = _mutex.guard();
            _closing = true;
            _publicCond.notifyAll();
            _mandatoryCond.notifyAll();
        }
        foreach (t; _threads)
            if (t !is null)
                try
                    t.join();
                catch (Throwable)
                {
                }
        _threads = null;
    }

    Mutex _mutex;
    Condition _publicCond;
    Condition _mandatoryCond;
    BlockingJob*[] _public;
    uint _publicHead;
    uint _publicCount;
    BlockingJob* _mandatoryHead;
    BlockingJob* _mandatoryTail;
    BlockingJob* _overflowHead; // `runWhole`'s jobs while the queue is full, oldest first
    BlockingJob* _overflowTail;
    uint _mandatoryCount;
    uint _idleOrdinary;
    bool _closing;
    Thread[] _threads;
}

// ── the process-wide shared pool ────────────────────────────────────────────

/// The bootstrap guard: a ready `.init` mutex has no
/// construction race and no runtime destructor — the one thing a lazily
/// created singleton's guard must be. Every access takes it (no fast path).
private __gshared Mutex gSharedGuard;
private __gshared BlockingPool* gShared;

/**
The process-wide pool supervision uses. Its workers are daemon threads, so
the runtime does not wait for them before module destruction, and the module
destructor below shuts the pool down. A `__gshared` reference keeps the holder
rooted. Creation failure is returned to the caller and $(B not) memoized:
the next caller retries under the same guard, and only a completed holder
is ever published.
*/
package IoResult!(BlockingPool*) sharedBlockingPool() @trusted
{
    auto guard = gSharedGuard.guard();
    if (gShared !is null)
        return ioOk(gShared);
    auto holder = new BlockingPool;
    auto created = BlockingPool.create(*holder, 0, 64, true);
    if (created.hasError)
        return ioErr!(BlockingPool*)(created.error);
    gShared = holder;
    return ioOk(holder);
}

/**
Runs `call` on the shared blocking pool when the caller is a scheduler
fiber, parking only that fiber until it returns; inline when the caller is
no scheduler fiber, or when the pool cannot take the job (absent, full,
shutting down, or an interrupt at its entry checkpoint, the only one a
blocking call has): `call` then runs on the caller's thread as it would
have without the pool. For a caller whose call may block for long and may
allocate or throw: what `call` throws is thrown again on the caller's
thread. A started call is never abandoned; it runs whole on one worker.
*/
R offloadBlocking(R)(scope R delegate() call) @trusted
{
    import std.traits : Unqual;
    import sparkles.event_horizon.sched : currentScheduler, onScheduler;

    if (!onScheduler())
        return call();
    auto pool = sharedBlockingPool();
    if (pool.hasError)
        return call();
    static struct Job
    {
        R delegate() call;
        static if (!is(R == void))
            Unqual!R result;
        Throwable thrown;
    }
    static void run(void* context) nothrow
    {
        auto job = cast(Job*) context;
        try
        {
            static if (is(R == void))
                job.call();
            else
                job.result = job.call();
        }
        catch (Throwable t)
            job.thrown = t;
    }
    Job job;
    job.call = call;
    auto ran = pool.value.run(currentScheduler(), &run, &job);
    if (ran.hasError)
        return call(); // not taken: run here, as without the pool
    if (job.thrown !is null)
        throw job.thrown;
    static if (!is(R == void))
        return job.result;
}

@("blocking_pool.offloadBlocking.runsOnAWorkerAndCarriesItsThrow")
@system unittest
{
    import core.thread.osthread : Thread;
    import sparkles.event_horizon.sched : Sched, schedOrSkip;

    // Off a scheduler: inline, on this thread.
    const here = Thread.getThis().id;
    assert(offloadBlocking(() => Thread.getThis().id) == here);
    Sched s;
    schedOrSkip(s);
    ThreadID ranOn;
    bool caught;
    auto r = s.run(() {
        ranOn = offloadBlocking(() => Thread.getThis().id);
        try
            offloadBlocking({ throw new Exception("thrown on the worker"); });
        catch (Exception e)
            caught = e.msg == "thrown on the worker";
    });
    assert(!r.hasError);
    assert(ranOn != ThreadID.init && ranOn != here, "the call ran on the scheduler's thread");
    assert(caught, "the worker's throw was not carried back");
}

/**
Shuts the shared pool down before the runtime tears the GC down.

Module destructors run before `gc_term`, whose last collection suspends
every live thread and resumes them without waiting before it unmaps the GC
heap. A daemon worker that has not yet left the suspend handler then reads
its `Thread` from unmapped memory, as soon as the main thread blocks at
exit. That crashed event-horizon's test binary on aarch64 and `capture`'s
examples on x86_64 (`examples/exit-after-capture.d` forces the schedule).
The workers are idle by then, so the join is immediate; a job still running
delays exit until it
returns, as `shutdown` documents. A later `sharedBlockingPool` caller gets
the closed pool, whose `run` reports `EPIPE`.
*/
shared static ~this() @trusted
{
    auto guard = gSharedGuard.guard();
    if (gShared !is null)
        cast(void) gShared.shutdown();
}

// ── tests ───────────────────────────────────────────────────────────────────

version (unittest)
{
    import core.time : msecs;

    import sparkles.event_horizon.sched : schedOrSkip;

    private struct SleepJob
    {
        int ms;
        int ran;
        shared bool started;
        ThreadID thread;
    }

    private void sleepCall(void* p) nothrow
    {
        import core.atomic : atomicStore;

        auto j = cast(SleepJob*) p;
        atomicStore(j.started, true);
        try
            Thread.sleep(j.ms.msecs);
        catch (Throwable)
        {
        }
        ++j.ran;
        try
            j.thread = Thread.getThis().id;
        catch (Throwable)
        {
        }
    }
}

version (unittest)
{
    /// Spawns a fiber that submits `job` on the public lane and records
    /// the outcome; a separate frame per call so each fiber owns its job.
    private void spawnPublicRunner(ref Sched s, BlockingPool* pool, SleepJob* job,
        int* errnoOut = null)
    {
        auto sp = &s;
        assert(!s.spawn(() {
            auto r = pool.run(*sp, &sleepCall, job);
            if (errnoOut !is null)
                *errnoOut = r.hasError ? r.error.code : 0;
        }).hasError);
    }

    /// Parks the calling fiber on in-ring sleeps until `flag` is set.
    private void waitUntil(ref Sched s, scope bool delegate() flag)
    {
        import sparkles.event_horizon.io : sleep;

        while (!flag())
            cast(void) sleep(s, 1.msecs);
    }
}

@("blockingPool.run.roundTripsThroughAWorker")
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 4).hasError);
    scope (exit) cast(void) pool.shutdown();

    auto r = s.run(() {
        SleepJob job = {ms: 1};
        assert(!pool.run(s, &sleepCall, &job).hasError);
        assert(job.ran == 1, "the call ran exactly once");
        assert(job.thread != Thread.getThis().id, "…on a worker, not the loop thread");
    });
    assert(!r.hasError);
}

@("blockingPool.saturation.publicEagainButMandatoryAdmits")
@system
unittest
{
    import core.atomic : atomicLoad;

    Sched s;
    schedOrSkip(s);
    // One ordinary worker, a one-entry public queue: `busy` occupies the
    // worker, `queued` fills the queue, so the third public job is refused
    // with EAGAIN — while the termination-critical lane still admits and
    // completes on the reserved worker.
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 1).hasError);
    scope (exit) cast(void) pool.shutdown();

    int thirdErrno = -1;
    bool mandatoryDone;
    // These outlive the root fiber. It returns once the mandatory reap
    // completes, while `busy` is still in its sleep and `queued` has not
    // started; the shell then reuses that frame (EFP2's exit check).
    SleepJob busy = {ms: 80};
    SleepJob queued = {ms: 1};
    SleepJob third = {ms: 1};
    auto r = s.run(() {
        spawnPublicRunner(s, &pool, &busy);
        waitUntil(s, () => atomicLoad(busy.started));
        spawnPublicRunner(s, &pool, &queued);
        waitUntil(s, () => pool._publicCount == 1);
        spawnPublicRunner(s, &pool, &third, &thirdErrno);
        waitUntil(s, () => thirdErrno != -1);
        SleepJob reap = {ms: 1};
        assert(!pool.runMandatory(s, &sleepCall, &reap).hasError);
        mandatoryDone = reap.ran == 1;
    });
    assert(!r.hasError);
    assert(thirdErrno == EAGAIN, "a full public queue refuses immediately");
    assert(mandatoryDone, "the mandatory lane never refuses");
}

@("blockingPool.cancellation.entryCheckpointOnlyThenUncancellable")
@system
unittest
{
    import sparkles.event_horizon.cause : FiberContext, Interrupt, InterruptKind,
        interruptFiber;

    Sched s;
    schedOrSkip(s);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 4).hasError);
    scope (exit) cast(void) pool.shutdown();

    FiberContext* sleeper;
    bool refusedAtEntry, completedDespiteInterrupt, latchedAfter;
    auto r = s.run(() {
        assert(!s.spawn(() {
            sleeper = s.currentContext();
            SleepJob job = {ms: 30};
            // Accepted before the interrupt lands: runs to completion, and
            // the latch is delivered only afterwards.
            auto ran = pool.run(s, &sleepCall, &job);
            completedDespiteInterrupt = !ran.hasError && job.ran == 1;
            latchedAfter = interruptRequested(*s.currentContext());
            // Now interrupted: the next submission is refused at entry.
            SleepJob never = {ms: 1};
            auto refused = pool.run(s, &sleepCall, &never);
            refusedAtEntry = refused.hasError
                && refused.error.code == ECANCELED && never.ran == 0;
        }).hasError);
        assert(!s.spawn(() {
            s.yieldNow();
            interruptFiber(sleeper, Interrupt(InterruptKind.cancelled));
        }).hasError);
    });
    assert(!r.hasError);
    assert(completedDespiteInterrupt && latchedAfter && refusedAtEntry);
}

version (unittest)
{
    // A job that reads a buffer on its caller's stack, as every RingVfs
    // primitive's job reads its name.
    private struct ReadJob
    {
        const(ubyte)[] buffer;
        ubyte[16] seen;
        int ran;
    }

    private void readCall(void* p) nothrow
    {
        auto j = cast(ReadJob*) p;
        j.seen[] = j.buffer[0 .. 16];
        ++j.ran;
    }
}

/// A job still queued when its caller is cancelled: the caller stays parked
/// until the job has run, so a buffer on its stack is read whole and
/// unchanged, never after the frame is gone (the coordinator's check of the
/// block-cloning review's declined finding, which concerns every RingVfs
/// primitive and `offloadBlocking`).
@("blockingPool.cancellation.queuedJobReadsItsCallersFrame")
@system
unittest
{
    import sparkles.event_horizon.cause : FiberContext, Interrupt, InterruptKind,
        interruptFiber;

    Sched s;
    schedOrSkip(s);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 4).hasError); // one worker
    scope (exit) cast(void) pool.shutdown();

    FiberContext* caller;
    bool intact, returnedAfterRun, latched;
    auto r = s.run(() {
        // The one worker busy for a while, so the next job waits queued.
        assert(!s.spawn(() {
            SleepJob busy = {ms: 60};
            cast(void) pool.run(s, &sleepCall, &busy);
        }).hasError);
        assert(!s.spawn(() {
            caller = s.currentContext();
            ubyte[16] onStack = 0x5a;
            ReadJob job;
            job.buffer = onStack[];
            auto ran = pool.run(s, &readCall, &job);
            returnedAfterRun = !ran.hasError && job.ran == 1;
            intact = job.seen == onStack;
            latched = interruptRequested(*s.currentContext());
        }).hasError);
        // Cancel the caller while its job is still queued behind the sleep.
        assert(!s.spawn(() {
            s.yieldNow();
            interruptFiber(caller, Interrupt(InterruptKind.cancelled));
        }).hasError);
    });
    assert(!r.hasError);
    assert(returnedAfterRun, "the cancelled caller returned before its queued job ran");
    assert(intact, "the queued job read its caller's buffer changed");
    assert(latched, "the interrupt was lost");
}

/// The same for `offloadBlocking`, on the shared pool: a call reading the
/// caller's stack, its fiber cancelled while the call runs, returns the
/// call's own result, read from the frame whole.
@("blocking_pool.offloadBlocking.cancelledCallerKeepsItsFrame")
@system
unittest
{
    import core.thread.osthread : Thread;
    import core.time : msecs;
    import sparkles.event_horizon.cause : FiberContext, Interrupt, InterruptKind,
        interruptFiber;

    Sched s;
    schedOrSkip(s);
    FiberContext* caller;
    bool intact;
    auto r = s.run(() {
        assert(!s.spawn(() {
            caller = s.currentContext();
            ubyte[16] onStack = 0xa5;
            const seen = offloadBlocking(() {
                Thread.sleep(30.msecs);
                ubyte[16] copy = onStack;
                return copy;
            });
            intact = seen == onStack;
        }).hasError);
        assert(!s.spawn(() {
            s.yieldNow();
            interruptFiber(caller, Interrupt(InterruptKind.cancelled));
        }).hasError);
    });
    assert(!r.hasError);
    assert(intact, "a cancelled caller's frame was not what its call read");
}

/// A fiber holding a pinning lock cannot park, so its job is refused
/// before it is published: nothing names the frame afterwards (codex
/// review 22). `runWhole` runs a job whole whatever interrupt its caller
/// carries, and waits for room in a full queue instead of refusing.
@("blockingPool.admission.pinnedRefusedFirstAndRunWholeAlwaysRuns")
@system
unittest
{
    import sparkles.base.sync.mutex : Mutex;
    import sparkles.event_horizon.cause : Interrupt, InterruptKind, interruptFiber;

    Sched s;
    schedOrSkip(s);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 1).hasError); // one worker, one slot
    scope (exit) cast(void) pool.shutdown();

    bool pinnedRefused, interruptedRan, waitedForRoom;
    auto r = s.run(() {
        assert(!s.spawn(() {
            Mutex m;
            ReadJob job;
            ubyte[16] bytes;
            job.buffer = bytes[];
            {
                auto g = m.guard();
                auto ran = pool.run(s, &readCall, &job);
                pinnedRefused = ran.hasError && ran.error.code == EDEADLK && job.ran == 0;
            }
            // Interrupted: `run` refuses at entry, `runWhole` runs.
            interruptFiber(s.currentContext(), Interrupt(InterruptKind.cancelled));
            auto whole = pool.runWhole(s, &readCall, &job);
            interruptedRan = !whole.hasError && job.ran == 1;
        }).hasError);
        // The one worker busy and the one slot taken: a third job waits.
        assert(!s.spawn(() {
            SleepJob busy = {ms: 40};
            cast(void) pool.run(s, &sleepCall, &busy);
        }).hasError);
        assert(!s.spawn(() {
            SleepJob queued = {ms: 1};
            cast(void) pool.run(s, &sleepCall, &queued);
        }).hasError);
        assert(!s.spawn(() {
            SleepJob third = {ms: 1};
            auto ran = pool.runWhole(s, &sleepCall, &third);
            waitedForRoom = !ran.hasError && third.ran == 1;
        }).hasError);
    });
    assert(!r.hasError);
    assert(pinnedRefused, "a pinned fiber's job was published");
    assert(interruptedRan, "runWhole refused an interrupted caller");
    assert(waitedForRoom, "runWhole refused on a full queue");
}

version (unittest)
{
    private shared bool flagSet, gaveUp;

    // Waits on a worker for a flag a fiber sets after a ring timer, giving
    // up after two seconds.
    private void waitForFlag(void*) nothrow
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread.osthread : Thread;
        import core.time : msecs;

        foreach (_; 0 .. 200)
        {
            if (atomicLoad(flagSet))
                return;
            try
                Thread.sleep(10.msecs);
            catch (Exception)
            {
            }
        }
        atomicStore(gaveUp, true);
    }
}

/// `runWhole` on a full queue waits without starving the loop's I/O: the
/// job ahead waits for a completion only a poll of the ring delivers
/// (codex review 23).
@("blockingPool.runWhole.fullQueueLetsIoComplete")
@system
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    static if (!__traits(compiles, sleep(s, 1.msecs)))
        return;
    else
    {
        BlockingPool pool;
        assert(!BlockingPool.create(pool, 1, 1).hasError); // one worker, one slot
        scope (exit) cast(void) pool.shutdown();
        atomicStore(flagSet, false);
        atomicStore(gaveUp, false);
        bool thirdRan;
        auto r = s.run(() {
            // The flag, set once a ring timer fires.
            assert(!s.spawn(() {
                cast(void) sleep(s, 20.msecs);
                atomicStore(flagSet, true);
            }).hasError);
            assert(!s.spawn(() { cast(void) pool.run(s, &waitForFlag, null); }).hasError);
            assert(!s.spawn(() {
                SleepJob queued = {ms: 1};
                cast(void) pool.run(s, &sleepCall, &queued);
            }).hasError);
            assert(!s.spawn(() {
                SleepJob third = {ms: 1};
                thirdRan = !pool.runWhole(s, &sleepCall, &third).hasError && third.ran == 1;
            }).hasError);
        });
        assert(!r.hasError);
        assert(!atomicLoad(gaveUp), "a full queue's wait starved the ring: the timer never fired");
        assert(thirdRan);
    }
}

version (unittest)
{
    // A flag of the test's own, which a worker waits for (giving up after
    // two seconds) while a fiber sets it after a ring timer.
    private struct FlagJob
    {
        shared bool started, set, gaveUp;
    }

    private void waitForOwnFlag(void* p) nothrow
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread.osthread : Thread;
        import core.time : msecs;

        auto j = cast(FlagJob*) p;
        atomicStore(j.started, true);
        foreach (_; 0 .. 200)
        {
            if (atomicLoad(j.set))
                return;
            try
                Thread.sleep(10.msecs);
            catch (Exception)
            {
            }
        }
        atomicStore(j.gaveUp, true);
    }
}

/// An interrupted caller of `runWhole` that finds the queue full parks while
/// it waits for room, as an uninterrupted one does: an interrupt latches
/// instead of ending each wait at once, which would spin the fiber without
/// yielding and stop the loop delivering the completions that drain the
/// queue.
@("blockingPool.runWhole.interruptedCallerWaitsWithoutSpinning")
@system
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : msecs;
    import sparkles.event_horizon.cause : Interrupt, InterruptKind, interruptFiber;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    static if (!__traits(compiles, sleep(s, 1.msecs)))
        return;
    else
    {
        BlockingPool pool;
        assert(!BlockingPool.create(pool, 1, 1).hasError); // one worker, one slot
        scope (exit) cast(void) pool.shutdown();
        FlagJob flag;
        bool queuedIn, thirdEntered, thirdRan, stillLatched;
        auto r = s.run(() {
            // The flag, set on a ring timer once the third caller is in.
            assert(!s.spawn(() {
                while (!thirdEntered)
                    cast(void) sleep(s, 1.msecs);
                cast(void) sleep(s, 5.msecs);
                atomicStore(flag.set, true);
            }).hasError);
            // The one worker, inside a job that waits for the flag.
            assert(!s.spawn(() { cast(void) pool.run(s, &waitForOwnFlag, &flag); }).hasError);
            // The one slot, taken once the worker is inside that job.
            assert(!s.spawn(() {
                while (!atomicLoad(flag.started))
                    cast(void) sleep(s, 1.msecs);
                SleepJob queued = {ms: 1};
                queuedIn = true;
                cast(void) pool.run(s, &sleepCall, &queued);
            }).hasError);
            // The queue full, an interrupted caller: room comes only after
            // the flag, which only the loop can set.
            assert(!s.spawn(() {
                while (!queuedIn)
                    cast(void) sleep(s, 1.msecs);
                interruptFiber(s.currentContext(), Interrupt(InterruptKind.cancelled));
                thirdEntered = true;
                SleepJob third = {ms: 1};
                thirdRan = !pool.runWhole(s, &sleepCall, &third).hasError && third.ran == 1;
                // The interrupt was latched, not lost: the next checkpoint
                // delivers it.
                auto next = sleep(s, 1.msecs);
                stillLatched = next.hasError && next.error.code == ECANCELED;
            }).hasError);
        });
        assert(!r.hasError);
        assert(!atomicLoad(flag.gaveUp),
            "an interrupted caller's wait for room spun: the timer never fired");
        assert(thirdRan);
        assert(stillLatched, "runWhole lost its caller's interrupt");
    }
}

@("blockingPool.shutdown.postsEveryAcceptedJobExactlyOnceThenRefuses")
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 2, 8).hasError);

    SleepJob[6] jobs;
    int[6] errnos = -1;
    bool refusedAfter;
    auto r = s.run(() {
        foreach (i, ref job; jobs)
        {
            job.ms = 5;
            spawnPublicRunner(s, &pool, &job, &errnos[i]);
        }
        assert(!s.spawn(() {
            // Every submitter parks right after its synchronous acceptance,
            // so once all six have started, all six are accepted.
            waitUntil(s, () {
                foreach (ref job; jobs)
                    if (!atomicLoad(job.started) && job.ran == 0)
                        return false;
                return true;
            });
            assert(!pool.shutdown().hasError);
            SleepJob late = {ms: 1};
            auto refused = pool.run(s, &sleepCall, &late);
            refusedAfter = refused.hasError && refused.error.code == EPIPE;
        }).hasError);
    });
    assert(!r.hasError);
    foreach (i, ref job; jobs)
        assert(errnos[i] == 0 && job.ran == 1,
            "accepted jobs complete exactly once across shutdown");
    assert(refusedAfter);
}

@("blockingPool.lifetime.poolsAndSchedulersInAnyCombination")
@system
unittest
{
    // Two pools bound to one scheduler, then eight short-lived pools in a
    // row: the scheduler owns its inbox, so nothing stale is left behind.
    Sched s;
    schedOrSkip(s);
    BlockingPool a, b;
    assert(!BlockingPool.create(a, 1, 4).hasError);
    assert(!BlockingPool.create(b, 1, 4).hasError);
    auto r = s.run(() {
        SleepJob ja = {ms: 1}, jb = {ms: 1};
        assert(!a.run(s, &sleepCall, &ja).hasError);
        assert(!b.run(s, &sleepCall, &jb).hasError);
        assert(ja.ran == 1 && jb.ran == 1);
        assert(!a.shutdown().hasError && !b.shutdown().hasError);
        foreach (_; 0 .. 8)
        {
            BlockingPool p;
            assert(!BlockingPool.create(p, 1, 2).hasError);
            SleepJob j = {ms: 1};
            assert(!p.run(s, &sleepCall, &j).hasError && j.ran == 1);
            assert(!p.shutdown().hasError);
        }
        SleepJob still = {ms: 1};
        BlockingPool last;
        assert(!BlockingPool.create(last, 1, 2).hasError);
        assert(!last.run(s, &sleepCall, &still).hasError && still.ran == 1);
        assert(!last.shutdown().hasError);
    });
    assert(!r.hasError);
}

@("blockingPool.lifetime.onePoolManySchedulerThreads")
@system
unittest
{
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 2, 8).hasError);
    scope (exit) cast(void) pool.shutdown();

    static void driver(BlockingPool* pool, int* ran)
    {
        Sched s;
        if (Sched.create(s).hasError)
            return;
        auto r = s.run(() {
            SleepJob j = {ms: 2};
            if (!pool.run(s, &sleepCall, &j).hasError)
                *ran = j.ran;
        });
        assert(!r.hasError);
    }

    static Thread startDriver(BlockingPool* pool, int* ran)
        => new Thread({ driver(pool, ran); }).start();

    int[3] ran;
    Thread[3] ts;
    foreach (i; 0 .. 3)
        ts[i] = startDriver(&pool, &ran[i]);
    foreach (t; ts)
        t.join();
    foreach (n; ran)
        assert(n == 1, "each scheduler thread got its own completion back");
}

@("blockingPool.fairness.bothLanesProgressUnderReplenishment")
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    // One ordinary worker plus the reserved one. Producers stop at a fixed
    // barrier (a finite observation protocol), and both counters must have
    // advanced while both queues were nonempty.
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 4).hasError);
    scope (exit) cast(void) pool.shutdown();

    int publicDone, mandatoryDone;
    auto r = s.run(() {
        foreach (i; 0 .. 6)
        {
            assert(!s.spawn(() {
                SleepJob j = {ms: 8};
                if (!pool.run(s, &sleepCall, &j).hasError)
                    ++publicDone;
            }).hasError);
            assert(!s.spawn(() {
                SleepJob j = {ms: 8};
                assert(!pool.runMandatory(s, &sleepCall, &j).hasError);
                ++mandatoryDone;
            }).hasError);
        }
    });
    assert(!r.hasError);
    assert(publicDone >= 4, "public jobs progress (a full queue may refuse some)");
    assert(mandatoryDone == 6, "every mandatory job completes");
}

@("blockingPool.shared.concurrentFirstAccessYieldsOneInstance")
@system
unittest
{
    import core.atomic : atomicOp;

    // Many threads race the very first access through the static guard:
    // every success sees the same holder and exactly one worker set exists.
    static shared int started;
    started = 0;
    static Thread startCaller(BlockingPool** slot)
        => new Thread({
            atomicOp!"+="(started, 1);
            while (atomicLoad(started) < 8)
                Thread.yield();
            auto got = sharedBlockingPool();
            if (!got.hasError)
                *slot = got.value;
        }).start();

    BlockingPool*[8] seen;
    Thread[8] ts;
    foreach (i; 0 .. 8)
        ts[i] = startCaller(&seen[i]);
    foreach (t; ts)
        t.join();
    foreach (p; seen)
        assert(p !is null && p is seen[0], "one process-wide holder");
    assert(seen[0]._threads.length >= 3, "one worker set: ordinary workers + reserved");
}

/// `runWhole` on a full queue waits without any op slot (codex review 24;
/// the d0afc447a review): every slot is pinned, so no timer can be
/// submitted, and the job ahead waits for a flag only a fiber of this loop
/// sets. The caller's job joins the overflow and the caller parks, so that
/// fiber runs; a wait that polled on a timer would spin.
@("blockingPool.runWhole.fullQueueNeedsNoOpSlot")
@system
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.sched : SchedOptions;

    Sched s;
    LoopConfig loopCfg;
    loopCfg.opSlots = 4;
    schedOrSkip(s, SchedOptions(), loopCfg);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 1).hasError); // one worker, one slot
    scope (exit) cast(void) pool.shutdown();
    FlagJob flag;
    bool queuedIn, thirdEntered, thirdRan;
    auto r = s.run(() {
        assert(!pool.prepare(s).hasError); // the waker's slot
        // The other three slots, pinned past the worker's give-up.
        foreach (_; 0 .. 3)
            assert(!s.spawn(() { cast(void) sleep(s, 2500.msecs); }).hasError);
        // The one worker, inside a job that waits for the flag.
        assert(!s.spawn(() { cast(void) pool.run(s, &waitForOwnFlag, &flag); }).hasError);
        // The one queue slot, once the worker is inside that job.
        assert(!s.spawn(() {
            while (!atomicLoad(flag.started))
                s.yieldNow();
            SleepJob queued = {ms: 1};
            queuedIn = true;
            cast(void) pool.run(s, &sleepCall, &queued);
        }).hasError);
        assert(!s.spawn(() {
            while (!queuedIn)
                s.yieldNow();
            thirdEntered = true;
            SleepJob third = {ms: 1};
            thirdRan = !pool.runWhole(s, &sleepCall, &third).hasError && third.ran == 1;
        }).hasError);
        // The flag, set by this loop once the third caller is in.
        assert(!s.spawn(() {
            while (!thirdEntered)
                s.yieldNow();
            s.yieldNow();
            atomicStore(flag.set, true);
        }).hasError);
    });
    assert(!r.hasError);
    assert(!atomicLoad(flag.gaveUp), "a full queue's wait spun: the loop's fiber never set the flag");
    assert(thirdRan);
}

@("blockingPool.prepare.armsTheWakerBeforeTheSlabCanFill")
@system
unittest
{
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.sched : SchedOptions;

    // A four-slot loop: prepared up front, the pool keeps working after
    // every ordinary slot is pinned by long sleeps — which is exactly the
    // state a mandatory reap meets at the end of a saturated run.
    Sched s;
    LoopConfig loopCfg;
    loopCfg.opSlots = 4;
    schedOrSkip(s, SchedOptions(), loopCfg);
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 1, 4).hasError);
    scope (exit) cast(void) pool.shutdown();

    auto r = s.run(() {
        assert(!pool.prepare(s).hasError);
        assert(!pool.prepare(s).hasError, "idempotent");
        // Pin the remaining user slots (the waker took one).
        foreach (_; 0 .. 3)
            assert(!s.spawn(() { cast(void) sleep(s, 200.msecs); }).hasError);
        s.yieldNow();
        SleepJob reap = {ms: 1};
        assert(!pool.runMandatory(s, &sleepCall, &reap).hasError && reap.ran == 1,
            "no op slot is needed once the waker is armed");
    });
    assert(!r.hasError);
}
