/**
The deterministic test executor (SPEC §10.3): `TestSched` runs fibers with
no ring and no real time — it satisfies `isFiberExecutor` (so every `scope_`
semantic works on it) and provides the `isWaker` view that `TestClock` and
`SimNet` park through. `advanceAndSettle` packages the quiescence
discipline: run until nothing is ready, advance virtual time to the next
deadline, repeat.

$(B Effects-side module): it builds on `core.thread.Fiber` directly, which
the import firewall permits (the ban covers ring/loop/scheduler modules).
GC-backed storage is fine here — this is test infrastructure.
*/
module sparkles.event_horizon.testing;

import core.thread.fiber : Fiber;
import core.time : Duration, MonoTime;

import sparkles.event_horizon.capability : hasDeadlineTimer, isFiberExecutor, isTimedWaker,
    ParkResult, SpawnOptions;
import sparkles.event_horizon.cause : CancelContext, cancelTree, FiberContext, Interrupt,
    interruptRequested, InterruptKind;
import sparkles.event_horizon.clock : TestClock;

/// The deterministic executor.
struct TestSched
{
    @disable this(this);

    /// The one-shot park/wake view (`isTimedWaker`) capabilities suspend through.
    static struct Waker
    {
        /// A prepared park identity: the task's context.
        alias Handle = FiberContext*;

        private TestSched* sched;

        /// The current task's handle.
        Handle prepare() @safe nothrow @nogc
            => sched.currentContext();

        /// Parks until `wake(h)`, or until the task's scope is cancelled;
        /// wake-before-park is a no-op park.
        ParkResult park(Handle h) @trusted nothrow
        {
            auto task = cast(TestTask) h.taskBacklink;
            if (task.wakePending)
            {
                task.wakePending = false;
                return ParkResult.woken;
            }
            if (interruptRequested(task.ectx))
                return ParkResult.interrupted;
            task.woken = false;
            task.ectx.cancelFn = &interruptPark;
            task.ectx.cancelCtx = cast(void*) task;
            Fiber.yield();
            task.ectx.cancelFn = null;
            task.ectx.cancelCtx = null;
            return task.woken ? ParkResult.woken : ParkResult.interrupted;
        }

        private static void interruptPark(void* ctx, Interrupt) nothrow @nogc
        {
            auto task = (() @trusted => cast(TestTask) ctx)();
            task.owner.enqueue(task);
        }

        /// Makes a parked task runnable (idempotent per prepared handle).
        void wake(Handle h) @safe nothrow
        {
            sched.wakeHandle(h);
        }

        /// Whether the task of `h` has an interruption waiting for it.
        bool interrupted(Handle h) scope @safe nothrow @nogc
            => interruptRequested(*h);

        // ── virtual time (`isTimedWaker`) ─────────────────────────────

        /// The executor's virtual time.
        MonoTime now() scope const @safe pure nothrow @nogc => sched._now;

        /// Wakes `h` when virtual time reaches `at`.
        void wakeAt(Handle h, MonoTime at) scope @safe nothrow
        {
            sched.insertTimer(Timer(at, h, null));
        }

        /// Forgets the instant `h` waits for, if there is one.
        void withdraw(Handle h) scope @safe nothrow @nogc
        {
            sched.removeTimer((in Timer t) => t.sleeper is h);
        }

        /// Advances virtual time by `d`; everything due happens in order.
        void advance(Duration d) scope @safe nothrow
        {
            sched.advanceTo(sched._now + d);
        }

        /// Advances exactly to the next pending instant; `false` if none.
        bool advanceToNext() scope @safe nothrow
        {
            if (sched._timers.length == 0)
                return false;
            sched.advanceTo(sched._timers[0].at);
            return true;
        }

        /// Handles that wait for an instant.
        size_t pendingWakes() scope const @safe pure nothrow @nogc
        {
            size_t n;
            foreach (ref t; sched._timers)
                n += t.sleeper !is null;
            return n;
        }
    }

    /// ditto
    Waker waker() return @safe nothrow @nogc
        => Waker((() @trusted => &this)());

    // ── the fiber-executor concept ───────────────────────────────────────

    /// The running task's effects-visible context.
    FiberContext* currentContext() @safe nothrow @nogc
    in (_running !is null, "not on a TestSched fiber")
        => &_running.ectx;

    /// Spawns a child bound to `node`; enqueued, never run inline.
    FiberContext* spawnFiber(scope CancelContext* node, in SpawnOptions opts,
        void delegate() body_) @trusted nothrow
    {
        auto t = new TestTask(&this, body_);
        t.ectx.daemon = opts.daemon;
        if (node !is null)
            node.addFiber(&t.ectx);
        ++_liveFibers;
        enqueue(t);
        return &t.ectx;
    }

    /// Suspends the current task until one `wake`.
    void park() @trusted nothrow
    in (_running !is null)
    {
        Fiber.yield();
    }

    /// Makes a parked task runnable.
    void wake(FiberContext* f) @trusted nothrow @nogc
    {
        enqueue(cast(TestTask) f.taskBacklink);
    }

    // ── deadlines in virtual time (`hasDeadlineTimer`, EHN44) ────────────

    /// Cancels `node`'s subtree when virtual time has advanced by `timeout`.
    void armDeadline(scope CancelContext* node, Duration timeout) @trusted nothrow
    in (!node.deadlineArmed, "node already carries a deadline")
    {
        node.deadlineAt = _now + timeout;
        node.deadlineArmed = true;
        insertTimer(Timer(node.deadlineAt, null, node));
    }

    /// Forgets `node`'s deadline; idempotent.
    void disarmDeadline(scope CancelContext* node) @safe nothrow @nogc
    {
        if (!node.deadlineArmed)
            return;
        node.deadlineArmed = false;
        removeTimer((in Timer t) => t.deadline is node);
    }

    // ── driving ──────────────────────────────────────────────────────────

    /// Spawns `root` and settles.
    void run(void delegate() root) @trusted
    {
        cast(void) spawnFiber(null, SpawnOptions.init, root);
        settle();
    }

    /// Runs ready tasks until none remain (quiescence: everything live is
    /// parked on a capability — a clock sleeper or a net waiter).
    void settle() @trusted
    {
        while (_readyHead !is null)
        {
            auto t = dequeue();
            _running = t;
            auto thrown = t.call(Fiber.Rethrow.no);
            _running = null;
            assert(thrown is null, "the shell catches all Throwables");
            if (t.state == Fiber.State.TERM)
                --_liveFibers;
            else if (++_waits == _hookAt)
                _hook();
        }
    }

    /// How often a fiber has begun to wait.
    uint waits() const @safe pure nothrow @nogc => _waits;

    /// Calls `then` when a fiber begins to wait for the `n`-th time, counted from
    /// one. A test that repeats a scenario for every `n` and cancels it there has
    /// cancelled it everywhere.
    void atWait(uint n, void delegate() then) @safe nothrow @nogc
    {
        _hookAt = n;
        _hook = then;
    }

    /// Tasks spawned and not yet finished.
    uint liveFibers() const @safe pure nothrow @nogc => _liveFibers;

    /**
    The interleaving harness's choice point: with `choose` set, each pick of
    the next task to run asks it for the index (below `ready`) of the ready
    task to run, in the order they became ready; unset, the first. Every
    pick's index is appended to `picked`, so a schedule is replayable and
    two runs' schedules compare.
    */
    uint delegate(uint ready) @safe nothrow choose;
    /// ditto
    uint[] picked;

private:
    final static class TestTask : Fiber
    {
        TestSched* owner;
        FiberContext ectx;
        TestTask nextReady;
        bool enqueued;
        bool wakePending;
        bool woken; /// the last park ended by a `wake`, not by an interrupt
        void delegate() body_;

        this(TestSched* owner, void delegate() dg) @trusted nothrow
        {
            super(&shell, 64 * 1024);
            this.owner = owner;
            this.body_ = dg;
            ectx.taskBacklink = cast(void*) this;
        }

        void shell()
        {
            Throwable defect;
            try
                body_();
            catch (Throwable t)
                defect = t;
            const fn = ectx.onExitFn;
            if (fn !is null)
            {
                auto ctx = ectx.onExitCtx;
                ectx.onExitFn = null;
                (() @trusted => fn(ctx, &ectx, defect))();
            }
            else
                assert(defect is null, "defect escaped a scope-less test fiber");
        }
    }

    void wakeHandle(FiberContext* h) @trusted nothrow
    {
        auto task = cast(TestTask) h.taskBacklink;
        if (task.state == Fiber.State.EXEC)
        {
            task.wakePending = true; // wake-before-park guard
            return;
        }
        task.woken = true;
        enqueue(task);
    }

    /// One pending instant: a handle to wake or a scope to cancel.
    static struct Timer
    {
        MonoTime at;
        FiberContext* sleeper;
        CancelContext* deadline;
    }

    /// Keeps the instants in order, and equal ones in order of arrival.
    void insertTimer(Timer t) @trusted nothrow
    {
        size_t i = _timers.length;
        while (i > 0 && _timers[i - 1].at > t.at)
            --i;
        _timers = _timers[0 .. i] ~ t ~ _timers[i .. $];
    }

    void removeTimer(scope bool delegate(in Timer) @safe pure nothrow @nogc matches)
        @safe nothrow @nogc
    {
        foreach (i, ref t; _timers)
            if (matches(t))
            {
                foreach (j; i + 1 .. _timers.length)
                    _timers[j - 1] = _timers[j];
                _timers = _timers[0 .. $ - 1];
                return;
            }
    }

    void advanceTo(MonoTime target) @safe nothrow
    {
        while (_timers.length > 0 && _timers[0].at <= target)
        {
            const due = (() @trusted => _timers[0])();
            _timers = _timers[1 .. $];
            _now = due.at;
            if (due.sleeper !is null)
                wakeHandle((() @trusted => cast(FiberContext*) due.sleeper)());
            else
            {
                auto node = (() @trusted => cast(CancelContext*) due.deadline)();
                node.deadlineArmed = false;
                cancelTree(node, Interrupt(InterruptKind.deadline));
            }
        }
        _now = target;
    }

    void enqueue(TestTask t) @safe nothrow @nogc
    {
        if (t.enqueued)
            return;
        t.enqueued = true;
        t.nextReady = null;
        if (_readyTail is null)
            _readyHead = _readyTail = t;
        else
        {
            _readyTail.nextReady = t;
            _readyTail = t;
        }
    }

    TestTask dequeue() @safe nothrow
    {
        uint ready;
        for (auto r = _readyHead; r !is null; r = r.nextReady)
            ++ready;
        uint at = choose is null ? 0 : choose(ready);
        if (at >= ready)
            at = ready - 1;
        if (choose !is null)
            picked ~= at;
        // Unlink the `at`-th ready task.
        TestTask prev;
        auto t = _readyHead;
        foreach (_; 0 .. at)
        {
            prev = t;
            t = t.nextReady;
        }
        if (prev is null)
            _readyHead = t.nextReady;
        else
            prev.nextReady = t.nextReady;
        if (_readyTail is t)
            _readyTail = prev;
        t.nextReady = null;
        t.enqueued = false;
        return t;
    }

    TestTask _readyHead, _readyTail;
    uint _waits, _hookAt;
    void delegate() _hook;
    TestTask _running;
    uint _liveFibers;
    MonoTime _now = MonoTime.zero;
    Timer[] _timers; // sorted by instant
}

static assert(isFiberExecutor!TestSched);
static assert(hasDeadlineTimer!TestSched);
static assert(isTimedWaker!(TestSched.Waker));

/// The quiescence discipline (SPEC §10.3): settle, advance virtual time to
/// the next deadline, repeat — until no task is ready and no sleeper is
/// pending. Returns the number of clock advances performed.
size_t advanceAndSettle(W)(ref TestSched sched, scope ref TestClock!W clock)
{
    size_t advances;
    sched.settle();
    while (clock.advanceToNext())
    {
        ++advances;
        sched.settle();
    }
    return advances;
}

// ── the M6 gate: a workflow entirely under virtual time, no real I/O ────────

@("testing.gate.retryUnderTestClockAndSimNet")
@system
unittest
{
    import core.time : MonoTime, msecs, seconds;

    import sparkles.event_horizon.capability : ctx, hasCaps;
    import sparkles.event_horizon.cause : Outcome;
    import sparkles.event_horizon.clock : TestClock, isClock;
    import sparkles.event_horizon.errors : IoError, IoResult, ioErr, ioOk;
    import sparkles.event_horizon.net : ipv4, isNet;
    import sparkles.event_horizon.schedule : exponential, recurs, retry;
    import sparkles.event_horizon.scope_ : withScope;
    import sparkles.event_horizon.sim_net : SimNet;

    const wallStart = MonoTime.currTime;

    TestSched sched;
    alias W = TestSched.Waker;
    auto env = ctx(TestClock!W(sched.waker()), SimNet!W(sched.waker()));
    static assert(hasCaps!(typeof(env), "clock", "net"));
    static assert(isClock!(TestClock!W));
    static assert(isNet!(SimNet!W));

    const addr = ipv4("10.0.0.1", 443);
    size_t attempts;
    bool served, gotGreeting;

    sched.run(() @trusted {
        cast(void) withScope!((ref sc) {
            // The "server side comes up late" controller: at virtual
            // t=25ms a listener appears and serves one greeting.
            sc.spawnDaemon({
                cast(void) env.clock.sleep(25.msecs);
                auto l = env.net.listen(addr);
                assert(l.hasValue);
                auto conn = l.value.accept();
                assert(conn.hasValue);
                served = true;
                cast(void) conn.value.sendAll(cast(const(ubyte)[]) "hi");
                conn.value.close();
            });

            // The client: connect with exponential backoff under virtual
            // time — attempts at t = 0, 10, 30 (the last one lands after
            // the server appears at t=25).
            auto outcome = retry(sc, env.clock,
                exponential(10.msecs) & recurs(5),
                delegate IoResult!uint() {
                    ++attempts;
                    auto conn = env.net.connect(addr);
                    if (conn.hasError)
                        return ioErr!uint(conn.error);
                    ubyte[8] buf;
                    auto got = conn.value.recvInto(buf[]);
                    assert(got.hasValue && got.value == 2);
                    gotGreeting = buf[0 .. 2] == cast(const(ubyte)[]) "hi";
                    conn.value.close();
                    return ioOk(got.value);
                });
            assert(!outcome.hasError, "the retry must eventually succeed");
            assert(outcome.value == 2);
        })(sched);
    });
    advanceAndSettle(sched, env.clock);

    assert(attempts == 3, "t=0 refused, t=10 refused, t=30 succeeds");
    assert(served && gotGreeting);
    assert(env.clock.now() - MonoTime.zero == 30.msecs,
        "virtual time advanced exactly through the backoff");
    assert(MonoTime.currTime - wallStart < 5.seconds,
        "no real sleeping happened");
    assert(sched.liveFibers == 0);
}

@("testing.gate.timeoutUnderVirtualTime")
@safe
unittest
{
    import core.time : msecs;

    import sparkles.event_horizon.clock : TestClock;
    import sparkles.event_horizon.errors : IoResult, ioOk;
    import sparkles.event_horizon.schedule : timeout;
    import sparkles.event_horizon.scope_ : withScope;

    TestSched sched;
    alias W = TestSched.Waker;
    auto clock = TestClock!W(sched.waker());

    bool sawTimeout;
    sched.run(() @trusted {
        cast(void) withScope!((ref sc) {
            auto slow = timeout(sc, clock, 50.msecs, delegate IoResult!int() {
                cast(void) clock.sleep(100.msecs); // far past the deadline
                return ioOk(1);
            });
            assert(slow.hasError);
            sawTimeout = slow.error.isTimeout;
        })(sched);
    });
    advanceAndSettle(sched, clock);
    assert(sawTimeout, "the deadline surfaces as Cause.interrupt(deadline)");
    assert(sched.liveFibers == 0);
}

@("testing.gate.raceFirstWinnerCancelsLosers")
@safe
unittest
{
    import core.time : msecs;

    import sparkles.event_horizon.clock : TestClock;
    import sparkles.event_horizon.errors : IoResult, ioOk;
    import sparkles.event_horizon.schedule : race;
    import sparkles.event_horizon.scope_ : withScope;

    TestSched sched;
    alias W = TestSched.Waker;
    auto clock = TestClock!W(sched.waker());

    int winner;
    sched.run(() @trusted {
        cast(void) withScope!((ref sc) {
            auto r = race(sc,
                delegate IoResult!int() {
                    cast(void) clock.sleep(30.msecs);
                    return ioOk(1);
                },
                delegate IoResult!int() {
                    cast(void) clock.sleep(10.msecs);
                    return ioOk(2);
                });
            assert(!r.hasError);
            winner = r.value;
        })(sched);
    });
    advanceAndSettle(sched, clock);
    assert(winner == 2, "the faster contender wins");
    assert(sched.liveFibers == 0);
}

@("testing.interrupt.loserEndsWithTheWinner")
@system
unittest
{
    import core.time : msecs, seconds;

    import sparkles.event_horizon.errors : ErrorKind, IoResult, ioOk;
    import sparkles.event_horizon.schedule : race;
    import sparkles.event_horizon.scope_ : withScope;

    TestSched sched;
    auto clock = TestClock!(TestSched.Waker)(sched.waker());
    MonoTime loserEnded, raceEnded;
    ErrorKind loserSaw;
    sched.run(() @trusted {
        cast(void) withScope!((ref sc) {
            auto r = race(sc,
                delegate IoResult!int() {
                    cast(void) clock.sleep(10.msecs);
                    return ioOk(1);
                },
                delegate IoResult!int() {
                    auto slept = clock.sleep(30.seconds);
                    loserSaw = slept.error.kind;
                    loserEnded = clock.now;
                    return ioOk(2);
                });
            assert(r.value == 1);
            raceEnded = clock.now;
        })(sched);
    });
    advanceAndSettle(sched, clock);
    assert(loserSaw == ErrorKind.cancelled);
    assert(loserEnded - MonoTime.zero == 10.msecs);
    assert(raceEnded - MonoTime.zero == 10.msecs);
    assert(clock.now - MonoTime.zero == 10.msecs, "no instant of the loser is left");
    assert(clock.pendingSleepers == 0 && sched.liveFibers == 0);
}

@("testing.deadline.virtualTime")
@system
unittest
{
    import core.time : msecs, seconds;

    import sparkles.event_horizon.scope_ : withDeadline;

    TestSched sched;
    auto clock = TestClock!(TestSched.Waker)(sched.waker());
    MonoTime ended;
    bool timedOut, second;
    sched.run(() @trusted {
        auto late = withDeadline!((ref sc) {
            assert(clock.sleep(1.seconds * 60).hasError);
        })(sched, 1.seconds);
        timedOut = late.hasError && late.error.isTimeout;
        ended = clock.now;

        // A deadline that is not reached leaves nothing behind.
        auto early = withDeadline!((ref sc) {
            assert(!clock.sleep(5.msecs).hasError);
        })(sched, 1.seconds);
        second = !early.hasError;
    });
    advanceAndSettle(sched, clock);
    assert(timedOut && second);
    assert(ended - MonoTime.zero == 1.seconds);
    assert(clock.now - MonoTime.zero == 1005.msecs);
}

@("testing.interrupt.wakeOfTheSameTurnWins")
@system
unittest
{
    import core.time : msecs;

    import sparkles.event_horizon.scope_ : withDeadline;

    TestSched sched;
    auto clock = TestClock!(TestSched.Waker)(sched.waker());
    bool slept;
    sched.run(() @trusted {
        // The deadline is armed first, so at 10 ms it fires before the
        // sleeper is woken; both happen before the fiber runs again.
        cast(void) withDeadline!((ref sc) {
            slept = !clock.sleep(10.msecs).hasError;
        })(sched, 10.msecs);
    });
    advanceAndSettle(sched, clock);
    assert(slept);
}

/// A scenario cancelled at each of its waits.
@("testing.TestSched.atWait")
@system
unittest
{
    import core.time : seconds;

    import sparkles.event_horizon.scope_ : Scope, withScope;

    static uint run(uint at, out uint finished)
    {
        TestSched sched;
        auto clock = TestClock!(TestSched.Waker)(sched.waker());
        uint done;
        sched.run(() {
            cast(void) withScope!((ref sc) {
                sched.atWait(at, () { sc.cancel(); });
                foreach (_; 0 .. 3)
                    done += !clock.sleep(1.seconds).hasError;
            })(sched);
        });
        advanceAndSettle(sched, clock);
        assert(sched.liveFibers == 0);
        finished = done;
        return sched.waits;
    }

    uint finished;
    assert(run(0, finished) == 3 && finished == 3);
    foreach (at; 1 .. 4)
    {
        cast(void) run(at, finished);
        assert(finished == at - 1);
    }
}

/// The interleaving harness's choice point: a chooser picks which ready
/// task runs, each pick is recorded, and the same choices replay the same
/// schedule.
@("testing.TestSched.chooserPicksAndRecords")
@system unittest
{
    string order;
    static void delegate() appending(string* to, char c) => () { *to ~= c; };
    TestSched s;
    s.choose = (uint ready) => ready - 1; // always the last ready
    s.run(() @trusted {
        auto sp = (() @trusted => &s)();
        foreach (c; "abc")
            cast(void) sp.spawnFiber(null, SpawnOptions.init, appending(&order, c));
    });
    assert(order == "cba", order);
    const first = s.picked.dup;
    string again;
    TestSched replay;
    size_t i;
    replay.choose = (uint ready) => first[i++];
    replay.run(() @trusted {
        auto sp = (() @trusted => &replay)();
        foreach (c; "abc")
            cast(void) sp.spawnFiber(null, SpawnOptions.init, appending(&again, c));
    });
    assert(again == order && replay.picked == first);
}
