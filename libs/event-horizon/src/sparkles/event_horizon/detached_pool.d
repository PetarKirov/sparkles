/**
Worker threads for system calls that may take long and cannot be cancelled: a
name lookup, a verdict on a certificate (networking.md EHN21, EHN22).

`BlockingPool` waits for a job it has accepted, because the job lives on the
caller's stack. Here the job owns every byte it touches, so a caller whose scope
is cancelled leaves at once and the worker frees the job when the system
returns. Until then the worker is lost to others, which is why the number of
workers and of waiting jobs is bounded and one kind of call has a pool of its
own.

A worker that finishes an abandoned job touches nothing but the job and the
pool, whose storage is therefore static:

---
private __gshared DetachedPool lookups = DetachedPool(maxWorkers: 16, maxWaiting: 64);
---

The workers are unknown to the garbage collector. It does not stop them, the
end of the program does not wait for them, and a job must not use it.

$(B Loop-side module.)
*/
module sparkles.event_horizon.detached_pool;

import core.atomic : atomicFetchSub, MemoryOrder;
import core.lifetime : emplace, moveEmplace;
import core.memory : pureFree, pureMalloc;
import core.stdc.errno : ECANCELED;
import core.thread.osthread : createLowLevelThread;
import core.thread.types : ThreadID;
import core.time : Duration, MonoTime, seconds;

import sparkles.base.sync : Condition, ManualResetEvent, Mutex, WaitStatus;
import sparkles.event_horizon.cause : interruptRequested;
import sparkles.event_horizon.errors : ErrorKind, IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.event_horizon.sched : Sched;

/// The pool. Threads are started when jobs need them and end when they have
/// been idle for a while. See the module's documentation about its storage.
struct DetachedPool
{
    @disable this(this);

    /// A pool of at most `maxWorkers` threads, with at most `maxWaiting` jobs
    /// waiting for one.
    this(uint maxWorkers, uint maxWaiting, Duration idleTime = 5.seconds) @safe pure nothrow @nogc
    in (maxWorkers > 0)
    {
        _maxWorkers = maxWorkers;
        _maxWaiting = maxWaiting;
        _idleTime = idleTime;
    }

    /**
    Runs `work` on `job` on a worker, parking the caller until it is done. `job`
    is moved to the worker and back.

    When the caller's scope is cancelled, this returns `ECANCELED` at once and
    `job` stays empty: a job that has not started is destroyed here, a running
    one by its worker when `work` returns. Without a free worker or a place to
    wait it fails with `resourceExhausted`, and the job was not taken.

    `@system`: the pool cannot check that everything `job` refers to belongs to
    it alone.
    */
    IoResult!void run(T)(ref T job, void function(ref T) nothrow @nogc work) @system
    {
        auto task = Sched.tryCurrent();
        if (task !is null && interruptRequested(*task.owner.currentContext()))
            return ioErr!void(ECANCELED, OpKind.none, IoErrorStage.submit, "caller interrupted");

        auto own = cast(Job!T*) pureMalloc(Job!T.sizeof);
        if (own is null)
            return exhausted("no memory for the job");
        emplace(own);
        own.head.execute = &Job!T.execute;
        own.head.dispose = &Job!T.dispose;
        own.work = work;
        moveEmplace(job, own.payload);

        if (!submit(&own.head))
        {
            moveEmplace(own.payload, job);
            own.dispose(&own.head);
            return exhausted("every worker is busy and too many jobs wait");
        }

        if (own.head.done.waitUntil(MonoTime.max, interruptible: true) == WaitStatus.ok)
        {
            moveEmplace(own.payload, job);
            release(&own.head);
            return ioOk();
        }
        abandon(&own.head);
        return ioErr!void(ECANCELED, OpKind.none, IoErrorStage.completion, "caller interrupted");
    }

    /// Jobs that wait or run, the abandoned ones included: a snapshot.
    uint inFlight() @safe nothrow @nogc
    {
        auto guard = _mutex.guard();
        return _inFlight;
    }

private:
    static IoResult!void exhausted(string context) @safe nothrow @nogc
        => ioErr!void(ErrorKind.resourceExhausted, OpKind.none, 0, IoErrorStage.submit, context);

    /// Queues `job` and sees to it that a worker takes it; `false` when full.
    bool submit(Head* job) nothrow @nogc
    {
        auto guard = _mutex.guard();
        if (_inFlight == _maxWorkers + _maxWaiting)
            return false;
        append(job);
        ++_inFlight;
        if (_queued <= _idle)
            _work.notifyOne();
        else if (_workers < _maxWorkers)
        {
            ++_workers;
            enum uint stackSize = 1 << 20; // the C library's name services are not frugal
            if (createLowLevelThread(&worker, stackSize) == ThreadID.init && --_workers == 0)
            {
                // Nobody would ever take it.
                remove(job);
                --_inFlight;
                return false;
            }
        }
        return true;
    }

    /// The caller has left. A job that still waits ends here.
    void abandon(Head* job) nothrow @nogc
    {
        {
            auto guard = _mutex.guard();
            if (job.queued)
            {
                remove(job);
                --_inFlight;
                job.owners = 1;
            }
        }
        release(job);
    }

    void worker() nothrow
    {
        version (Posix)
        {
            import core.sys.posix.pthread : pthread_detach, pthread_self;

            pthread_detach(pthread_self()); // nobody joins it
        }

        for (;;)
        {
            Head* job;
            {
                auto guard = _mutex.guard();
                while (_first is null)
                {
                    ++_idle;
                    const woken = _work.waitUntil(guard, MonoTime.currTime + _idleTime);
                    --_idle;
                    if (!woken && _first is null)
                    {
                        --_workers;
                        return;
                    }
                }
                job = _first;
                remove(job);
            }
            job.execute(job);
            {
                // Before the caller hears of it, so that it finds room.
                auto guard = _mutex.guard();
                --_inFlight;
            }
            job.done.set();
            release(job);
        }
    }

    // ── the queue; the lock is held ─────────────────────────────────────────

    void append(Head* job) @safe pure nothrow @nogc
    {
        job.queued = true;
        job.previous = _last;
        (_last is null ? _first : _last.next) = job;
        _last = job;
        ++_queued;
    }

    void remove(Head* job) @safe pure nothrow @nogc
    {
        job.queued = false;
        (job.previous is null ? _first : job.previous.next) = job.next;
        (job.next is null ? _last : job.next.previous) = job.previous;
        job.next = job.previous = null;
        --_queued;
    }

    Mutex _mutex;
    Condition _work;
    Head* _first, _last;
    uint _queued, _inFlight, _workers, _idle;
    uint _maxWorkers, _maxWaiting;
    Duration _idleTime;
}

private:

/// What the pool knows of a job. It is freed by the last of its two owners, the
/// caller and the worker.
struct Head
{
    @disable this(this);

    Head* next, previous;
    void function(Head*) nothrow @nogc execute, dispose;
    ManualResetEvent done;
    shared uint owners = 2;
    bool queued; // guarded by the pool's lock
}

struct Job(T)
{
    @disable this(this);

    Head head; // first: a `Head*` of a job points to the job
    void function(ref T) nothrow @nogc work;
    T payload;

    static void execute(Head* head) nothrow @nogc
    {
        auto job = cast(Job*) head;
        job.work(job.payload);
    }

    static void dispose(Head* head) nothrow @nogc
    {
        auto job = cast(Job*) head;
        destroy!false(job.payload);
        pureFree(job);
    }
}

void release(Head* job) nothrow @nogc
{
    if (atomicFetchSub!(MemoryOrder.acq_rel)(job.owners, 1) == 1)
        job.dispose(job);
}

// ── tests ───────────────────────────────────────────────────────────────────

version (unittest)
{
    import core.atomic : atomicLoad, atomicOp;
    import core.time : msecs;

    /// A job that waits for its gate and counts its end.
    private struct Gated
    {
        @disable this(this);

        ManualResetEvent* gate;
        shared(uint)* ran, freed;
        int answer;

        ~this() nothrow @nogc
        {
            if (freed !is null)
                atomicOp!"+="(*freed, 1);
        }

        static void work(ref Gated g) nothrow @nogc
        {
            g.gate.wait();
            g.answer = 42;
            atomicOp!"+="(*g.ran, 1);
        }
    }

    private void eventually(scope bool delegate() done) @system
    {
        import core.thread : Thread;

        foreach (_; 0 .. 2000)
        {
            if (done())
                return;
            Thread.sleep(1.msecs);
        }
        assert(false, "it did not happen within two seconds");
    }
}

@("detachedPool.run.movesTheJobThereAndBack")
@system unittest
{
    import sparkles.event_horizon.sched : schedOrSkip;

    static __gshared DetachedPool pool = DetachedPool(2, 2);
    static __gshared ManualResetEvent gate;
    static shared uint ran, freed;
    gate.set();
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto job = Gated(&gate, &ran, &freed);
        assert(!pool.run(job, &Gated.work).hasError);
        assert(job.answer == 42 && atomicLoad(ran) == 1);
        assert(pool.inFlight == 0);
    });
    assert(!r.hasError);
    eventually(() => atomicLoad(freed) == 1); // the caller's value, and no other
}

@("detachedPool.abandon.aRunningJobOutlivesItsCallerAndTheScheduler")
@system unittest
{
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.sched : schedOrSkip;
    import sparkles.event_horizon.scope_ : withDeadline;

    static __gshared DetachedPool pool = DetachedPool(1, 1);
    static __gshared ManualResetEvent gate;
    static shared uint ran, freed;
    {
        Sched s;
        schedOrSkip(s);
        auto r = s.run(() {
            const before = MonoTime.currTime;
            uint ticks;
            auto outcome = withDeadline!((ref sc) {
                sc.spawn(() {
                    // The loop goes on while the worker is stuck.
                    while (!sleep(s, 5.msecs).hasError)
                        ++ticks;
                });
                auto job = Gated(&gate, &ran, &freed);
                assert(pool.run(job, &Gated.work).error.kind == ErrorKind.cancelled);
                assert(job.gate is null, "the job is the worker's now");
            })(s, 100.msecs);
            const took = MonoTime.currTime - before;
            assert(outcome.hasError && outcome.error.isTimeout);
            assert(took >= 100.msecs && took < 1.seconds);
            assert(ticks > 5);
        });
        assert(!r.hasError);
    }
    assert(atomicLoad(ran) == 0 && atomicLoad(freed) == 0 && pool.inFlight == 1);
    gate.set();
    eventually(() => atomicLoad(freed) == 1);
    assert(atomicLoad(ran) == 1);
    eventually(() => pool.inFlight == 0);
}

@("detachedPool.abandon.aWaitingJobLeavesTheQueue")
@system unittest
{
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.sched : schedOrSkip;
    import sparkles.event_horizon.scope_ : withDeadline, withScope;

    static __gshared DetachedPool pool = DetachedPool(1, 1);
    static __gshared ManualResetEvent gate;
    static shared uint ran, freed, neverRan, freedAtOnce;
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawn(() {
                auto job = Gated(&gate, &ran, &freed);
                assert(!pool.run(job, &Gated.work).hasError);
            });
            cast(void) sleep(s, 5.msecs); // the child's job takes the worker
            auto waited = withDeadline!((ref inner) {
                auto job = Gated(&gate, &neverRan, &freedAtOnce);
                assert(pool.run(job, &Gated.work).error.kind == ErrorKind.cancelled);
                assert(atomicLoad(freedAtOnce) == 1);
            })(s, 20.msecs);
            assert(waited.hasError);
            assert(pool.inFlight == 1, "its place is free again");
            gate.set();
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(atomicLoad(ran) == 1 && atomicLoad(neverRan) == 0);
}

@("detachedPool.run.refusesWhenFull")
@system unittest
{
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.sched : schedOrSkip;
    import sparkles.event_horizon.scope_ : withScope;

    static __gshared DetachedPool pool = DetachedPool(16, 64);
    static __gshared ManualResetEvent gate;
    static shared uint ran, freed;
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            foreach (_; 0 .. 80)
                sc.spawn(() {
                    auto job = Gated(&gate, &ran, &freed);
                    assert(!pool.run(job, &Gated.work).hasError);
                    assert(job.answer == 42);
                });
            while (pool.inFlight < 80)
                cast(void) sleep(s, 1.msecs);
            auto job = Gated(&gate, &ran, &freed, 7);
            assert(pool.run(job, &Gated.work).error.kind == ErrorKind.resourceExhausted);
            assert(job.answer == 7, "a refused job stays the caller's");
            gate.set();
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(atomicLoad(ran) == 80);
}

@("detachedPool.workers.endWhenIdleAndComeBack")
@system unittest
{
    static __gshared DetachedPool pool = DetachedPool(4, 4, 10.msecs);
    static __gshared ManualResetEvent gate;
    static shared uint ran, freed;
    gate.set();
    foreach (round; 1 .. 4)
    {
        // Outside a fiber the calling thread waits.
        auto job = Gated(&gate, &ran, &freed);
        assert(!pool.run(job, &Gated.work).hasError);
        assert(atomicLoad(ran) == round);
        eventually(() {
            auto guard = pool._mutex.guard();
            return pool._workers == 0;
        });
    }
}

@("detachedPool.exit.childBody")
@system unittest
{
    import std.process : environment;
    import sparkles.event_horizon.sched : schedOrSkip;
    import sparkles.event_horizon.scope_ : withDeadline;

    // The body of the test below, in a process of its own.
    if (environment.get("EH_DETACHED_CHILD", "") == "")
        return;
    static __gshared DetachedPool pool = DetachedPool(1, 0);
    static __gshared ManualResetEvent never;
    static shared uint ran, freed;
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        cast(void) withDeadline!((ref sc) {
            auto job = Gated(&never, &ran, &freed);
            cast(void) pool.run(job, &Gated.work);
        })(s, 10.msecs);
    });
    assert(!r.hasError && pool.inFlight == 1);
}

@("detachedPool.exit.doesNotWaitForAStuckWorker")
@system unittest
{
    import std.file : thisExePath;
    import std.process : Config, environment, kill, spawnProcess, tryWait, wait;

    auto child = spawnProcess([thisExePath, "--no-runner", "-i",
        `detachedPool\.exit\.childBody`, "-t", "1"], ["EH_DETACHED_CHILD": "1"]);
    const before = MonoTime.currTime;
    for (;;)
    {
        import core.thread : Thread;

        const state = tryWait(child);
        if (state.terminated)
        {
            assert(state.status == 0);
            return;
        }
        if (MonoTime.currTime - before > 5.seconds)
        {
            kill(child);
            wait(child);
            assert(false, "the program waited for its stuck worker");
        }
        Thread.sleep(5.msecs);
    }
}
