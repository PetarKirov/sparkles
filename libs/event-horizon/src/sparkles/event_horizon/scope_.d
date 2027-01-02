/**
Structured concurrency (SPEC §8): `Scope` transcribes Eio's `Switch` /
Trio's nursery over the abstract fiber executor — the body counts as a
member, exit joins all children, the first failure cancels siblings (by
policy), daemons are reaped once only daemons remain, and the join itself is
uncancellable (outer cancellation reaches the children instead).

$(B Effects-side module): imports only `cause`, `capability`, and `errors` —
a mock executor makes every semantic here unit-testable with no ring.
*/
module sparkles.event_horizon.scope_;

import core.lifetime : move;
import core.stdc.errno : ECANCELED, ENOBUFS;
import core.time : Duration;

import sparkles.base.expected : Expected;

import sparkles.event_horizon.capability : SpawnOptions, hasDeadlineTimer, isFiberExecutor;
import sparkles.event_horizon.cause;
import sparkles.event_horizon.errors : ioError, IoError, IoErrorStage, IoResult, NoGcHook, OpKind, ioErr, ioOk;

/// What the scope does when a child records a cause.
enum OnChildFailure : ubyte
{
    cancelSiblings, /// the first cause cancels every other child (the default)
    collect,        /// children run to completion; the first cause still wins
}

/// Per-scope options.
struct ScopeOptions
{
    OnChildFailure onFailure = OnChildFailure.cancelSiblings;
}

/**
A structured-concurrency scope (SPEC §8.1). Non-copyable and
address-pinned: children hold pointers into it for the whole of `withScope`
— sound because the join guarantees every child terminates before the frame
dies. Constructed only by `withScope`/`withDeadline`.
*/
/// The scope concept (SPEC §8.1): a structured-concurrency nursery carrying a
/// typed error channel, over which the tier-C drivers (`effect.run`) are
/// generic.
enum bool isScope(Sc) = is(Sc.ErrorType)
    && __traits(hasMember, Sc, "spawn")
    && __traits(hasMember, Sc, "fork")
    && __traits(hasMember, Sc, "cancel")
    && __traits(hasMember, Sc, "fail");

struct Scope(X, E = IoError)
if (isFiberExecutor!X)
{
    /// The typed-error channel this scope carries (for generic drivers).
    alias ErrorType = E;

    @disable this();
    @disable this(this);

    /// Spawns a child bound to this scope; its defect (escaped `Throwable`)
    /// feeds the failure policy as `Cause.die`. `body_` is an ordinary
    /// delegate (see `Sched.spawn` — a capturing closure's frame must
    /// outlive this call). Returns whether a fiber slot was accepted; a
    /// rejection still records the scope's ordinary ENOBUFS failure.
    bool spawn(void delegate() body_)
    {
        return spawnImpl(body_, SpawnOptions(daemon: false));
    }

    /// As `spawn`, but a refusal is the caller's to report: the scope does not fail.
    bool trySpawn(void delegate() body_)
        => tryAttach(&node, body_, SpawnOptions(daemon: false));

    /**
    Spawns a child that owns `value`: it is moved to the child before the child
    can run, `fn` gets it by reference, and it is destroyed when the child ends
    or when the spawn is refused. This is how a loop hands each connection it
    accepts to a fiber of its own, where a delegate that captured the loop's
    variable would find it gone.

    It takes nothing from the garbage collector itself. A delegate `fn` that
    captures needs a closure, as with `spawn`; a function does not. Returns
    whether a fiber slot was accepted; a rejection records the scope's ordinary
    failure.
    */
    bool spawnWith(V, F)(V value, F fn)
    if (is(typeof((ref V v, ref F f) { f(v); })))
    {
        if (trySpawnWith(move(value), fn))
            return true;
        fail(Cause!E.fromFailure(ioError(ENOBUFS, OpKind.none,
            IoErrorStage.submit, "no fiber or no memory for a child")));
        return false;
    }

    /// Spawns a daemon child: it does not keep the scope alive and is
    /// reaped with `InterruptKind.daemon` once only daemons remain. Returns
    /// whether a fiber slot was accepted.
    bool spawnDaemon(void delegate() body_)
    {
        return spawnImpl(body_, SpawnOptions(daemon: true));
    }

    /// As `spawnDaemon`, but a refusal is the caller's to report: the scope does not
    /// fail.
    bool trySpawnDaemon(void delegate() body_)
        => tryAttach(&node, body_, SpawnOptions(daemon: true));

    /// Forks a child whose typed outcome is collected via `handle.join`
    /// (fail/die/interrupt travel to the join, not the scope policy).
    void fork(T)(ref JoinHandle!(T, E) handle,
        Expected!(T, E, NoGcHook) delegate() body_) @trusted
    {
        handle._body = body_;
        handle._scopeHook = &childExit;
        handle._scopeCtx = cast(void*) &this;
        handle._wakeFn = &wakeWaiter;
        handle._wakeCtx = cast(void*) _exec;
        auto child = _exec.spawnFiber(&node, SpawnOptions.init,
            &handle.runShell);
        if (child is null)
        {
            handle._cause = Cause!E.fromFailure(
                ioError(ENOBUFS, OpKind.none, IoErrorStage.submit,
                    "fiber slab exhausted"));
            handle._isErr = true;
            handle._done = true;
            return;
        }
        child.onExitFn = &JoinHandle!(T, E).exitShim;
        child.onExitCtx = cast(void*) &handle;
        ++_childCount;
    }

    /// Joins a handle forked by this scope using its owning executor. The handle
    /// must still occupy its original slot. A foreign scope's handle is a
    /// programming error, not a request to switch schedulers.
    Outcome!(T, E) join(T)(ref JoinHandle!(T, E) handle)
    {
        assert((() @trusted => handle._scopeCtx is cast(void*) &this)(),
            "join handle belongs to another scope");
        return handle.join(*_exec);
    }

    /// Requests cancellation of the subtree — idempotent, first reason
    /// wins; never blocks (children observe at checkpoints or via their
    /// in-flight cancel functions; the join collects them).
    void cancel(Interrupt reason = Interrupt(InterruptKind.cancelled)) @safe nothrow @nogc
    {
        cancelTree(&node, reason);
    }

    /// Records a failure (Eio's `Switch.fail`): the first cause wins and —
    /// under `cancelSiblings` — sweeps the subtree; later causes are counted.
    void fail(Cause!E cause) @safe nothrow @nogc
    {
        if (_failed)
        {
            ++_firstCause.suppressedCount;
            return;
        }
        _failed = true;
        _firstCause = cause;
        if (_opts.onFailure == OnChildFailure.cancelSiblings)
            cancelTree(&node, Interrupt(InterruptKind.cancelled));
    }

    /// LIFO cleanup hook, run at scope exit under `protect`. Fixed
    /// capacity (the open-issues storage question's simple arm); exceeding
    /// it is a defect.
    ///
    /// `@system`: the hook runs after the scope's body has returned, so what
    /// it refers to must outlive the body, and only the caller can see that.
    void onExit(scope void delegate() nothrow @nogc hook) @system
    in (_exitHookCount < _exitHooks.length, "onExit capacity exceeded")
    {
        _exitHooks[_exitHookCount++] = cast(void delegate() nothrow @nogc) hook;
    }

package:
    this(X* exec, ScopeOptions opts) @trusted nothrow @nogc
    {
        _exec = exec;
        _opts = opts;
    }

    bool spawnImpl(void delegate() body_, SpawnOptions opts)
        => attach(&node, body_, opts);

    /// As `spawnWith`, but a refusal is the caller's to report: the scope does
    /// not fail.
    bool trySpawnWith(V, F)(V value, F fn)
    if (is(typeof((ref V v, ref F f) { f(v); })))
    {
        auto parcel = Parcel!(V, F).make(value, fn);
        if (parcel is null)
            return false;
        if (tryAttach(&node, &parcel.run, SpawnOptions(daemon: false)))
            return true;
        parcel.dispose();
        return false;
    }

    /**
    Spawns a child under `shield` — an `isProtected` node the owner has
    placed beneath this scope's node (SPEC §8.2) — so that neither this
    scope's own sweep (`cancel`, `fail`, a defect) nor an enclosing
    cancellation or deadline reaches it. The child is an ordinary member
    for the join: the scope cannot exit until it ends, and only the
    $(B owner) can end it (`cancelTree(shield, …)` / `interruptFiber`) at
    its terminal boundary — the shape a supervision needs for workers that
    must outlive the cancellation of the run they serve (a drain whose read
    must reach its terminal completion, a reap that must consume the
    child). A shielded body must catch every `Throwable` it can raise: an
    escaping defect fails the scope through the ordinary sweep, which does
    not reach the shielded siblings — the owner's failure guard has to.

    Package-private: the owner-driven lifetime is a library discipline, not
    a public API. Returns whether a fiber slot was accepted; a rejection
    records the scope's ordinary `ENOBUFS` failure.
    */
    bool spawnShielded(void delegate() body_, scope CancelContext* shield)
    in (shield.isProtected, "a shield node is protected")
    in (shield.parent is &node, "the shield hangs beneath this scope's node")
        => attach(shield, body_, SpawnOptions(daemon: false));

    bool attach(scope CancelContext* under, void delegate() body_,
        SpawnOptions opts)
    {
        if (tryAttach(under, body_, opts))
            return true;
        fail(Cause!E.fromFailure(ioError(ENOBUFS, OpKind.none,
            IoErrorStage.submit, "fiber slab exhausted")));
        return false;
    }

    bool tryAttach(scope CancelContext* under, void delegate() body_,
        SpawnOptions opts)
    {
        auto child = _exec.spawnFiber(under, opts, body_);
        if (child is null)
            return false;
        child.onExitFn = &childExit;
        child.onExitCtx = (() @trusted => cast(void*) &this)();
        ++_childCount;
        if (opts.daemon)
            ++_childDaemons;
        return true;
    }

    /// Runs on each exiting child fiber (SPEC §8.6): accounting, defect
    /// routing, and the joiner wake. The fiber leaves whichever node it
    /// actually ran under — the scope's own, or a shield beneath it.
    static void childExit(void* p, FiberContext* self, Throwable defect) nothrow
    {
        auto sc = (() @trusted => cast(Scope!(X, E)*) p)();
        if (self.cancelContext !is null)
            self.cancelContext.removeFiber(self);
        --sc._childCount;
        if (self.daemon)
            --sc._childDaemons;
        if (defect !is null)
            sc.fail(Cause!E.fromDefect(defect));
        if (sc._joinerWaiting
            && (sc._childCount == sc._childDaemons || sc._childCount == 0))
            sc._exec.wake(sc._joiner);
    }

    static void wakeWaiter(void* execPtr, FiberContext* waiter) nothrow @nogc
    {
        auto exec = (() @trusted => cast(X*) execPtr)();
        exec.wake(waiter);
    }

    /// The join protocol (SPEC §8.1): park until only daemons remain, reap
    /// them, park until empty, then run the exit hooks LIFO under protect.
    void joinPhase()
    {
        while (_childCount > _childDaemons)
        {
            _joinerWaiting = true;
            _exec.park();
            _joinerWaiting = false;
        }
        if (_childDaemons > 0)
        {
            // For a daemon whose own scope is being cancelled just now: it is
            // interrupted when it comes back from there.
            node.reapingDaemons = true;
            for (auto f = node.firstFiber; f !is null; f = f.nextSibling)
                if (f.daemon)
                    interruptFiber(f, Interrupt(InterruptKind.daemon));
            // Only daemons are left, so the scopes beneath are theirs: one that
            // waits in there is a member of that scope and not of this one.
            for (auto c = node.firstChild; c !is null; c = c.nextSibling)
                if (!c.isProtected)
                    cancelTree(c, Interrupt(InterruptKind.daemon));
            while (_childCount > 0)
            {
                _joinerWaiting = true;
                _exec.park();
                _joinerWaiting = false;
            }
        }
        // Exit hooks: LIFO, shielded (SPEC §8.1).
        auto joiner = _exec.currentContext();
        ++joiner.protectDepth;
        scope (exit) --joiner.protectDepth;
        while (_exitHookCount > 0)
            (() @trusted => _exitHooks[--_exitHookCount]())(); // vouched for in `onExit`
    }

    CancelContext node;
    X* _exec;
    FiberContext* _joiner;
    bool _joinerWaiting;
    bool _failed;
    Cause!E _firstCause;
    uint _childCount;
    uint _childDaemons;
    ScopeOptions _opts;
    void delegate() nothrow @nogc[8] _exitHooks;
    ubyte _exitHookCount;
}

/// What `Scope.spawnWith` hands to a child, on the C heap.
private struct Parcel(V, F)
{
    import core.memory : GC, pureFree, pureMalloc;
    import std.traits : hasIndirections;

    /// The collector does not look at the C heap by itself.
    private enum bool scanned = hasIndirections!V || hasIndirections!F;

    private V _value;
    private F _fn;

    @disable this(this);

    static Parcel* make(ref V value, ref F fn) @trusted
    {
        import core.lifetime : moveEmplace;

        auto parcel = cast(Parcel*) pureMalloc(Parcel.sizeof);
        if (parcel is null)
            return null;
        moveEmplace(value, parcel._value);
        moveEmplace(fn, parcel._fn);
        static if (scanned)
            GC.addRange(parcel, Parcel.sizeof, typeid(Parcel));
        return parcel;
    }

    /// The child's body.
    void run()
    {
        // Not `scope (exit)`: an `Error` may skip it.
        try
            _fn(_value);
        catch (Throwable t)
        {
            dispose();
            throw t;
        }
        dispose();
    }

    void dispose()
    {
        destroy!false(_value);
        () @trusted {
            static if (scanned)
                GC.removeRange(&this);
            pureFree(&this);
        }();
    }
}

/**
A caller-owned result slot for `Scope.fork` (SPEC §8.1); lives on the
forker's frame. `join` parks until the forked fiber finishes and yields its
outcome exactly once. Interrupt latching is authoritative: a body that
swallows the `ECANCELED` error still joins as `Cause.interrupt` ("you
cannot silently drop a cancel", SPEC §8.4).
*/
struct JoinHandle(T, E = IoError)
{
    @disable this(this);

    /// Parks until the forked fiber finishes; the outcome, exactly once.
    Outcome!(T, E) join(X)(ref X exec) if (isFiberExecutor!X)
    {
        while (!_done)
        {
            _waiter = exec.currentContext();
            exec.park();
        }
        _waiter = null;
        if (_isErr)
            return outcomeErr!(T, E)(_cause);
        static if (is(T == void))
            return outcomeOk!E();
        else
            return outcomeOk!E(move(_value));
    }

package:
    /// The forked fiber's body: runs the stored delegate and records the
    /// typed outcome. (A member-function delegate over this handle — no
    /// closure allocation.)
    void runShell()
    {
        auto r = _body();
        if (r.hasError)
        {
            _cause = Cause!E.fromFailure(r.error);
            _isErr = true;
        }
        else
        {
            static if (!is(T == void))
                _value = move(r.value);
        }
        _resultStored = true;
    }

    /// The exit hook (runs after `runShell` on the child fiber): defect and
    /// interrupt routing, then the scope's own accounting.
    static void exitShim(void* p, FiberContext* self, Throwable defect) nothrow
    {
        auto h = (() @trusted => cast(JoinHandle!(T, E)*) p)();
        if (defect !is null)
        {
            h._cause = Cause!E.fromDefect(defect);
            h._isErr = true;
        }
        else if (self.interrupted)
        {
            // Latching is authoritative: a swallowed ECANCELED still joins
            // as an interrupt (SPEC §8.4).
            h._cause = Cause!E.fromInterrupt(self.pendingInterrupt);
            h._isErr = true;
        }
        else
            assert(h._resultStored, "runShell must have stored a result");
        h._done = true;
        if (h._waiter !is null)
            h._wakeFn(h._wakeCtx, h._waiter);
        h._scopeHook(h._scopeCtx, self, null); // accounting only
    }

    Expected!(T, E, NoGcHook) delegate() _body;
    static if (!is(T == void))
        T _value;
    Cause!E _cause;
    bool _isErr;
    ExitFn _scopeHook;
    void* _scopeCtx;
    void function(void*, FiberContext*) nothrow @nogc _wakeFn;
    void* _wakeCtx;
    FiberContext* _waiter;
    bool _done;
    bool _resultStored;
}

/**
Runs `fn(ref Scope)` with a fresh child scope (SPEC §8.1). The calling
fiber counts as a member for cancellation targeting (a deadline or cancel
sweeping the scope interrupts the body's own awaits); the join runs after
the body returns, and is itself uncancellable.

Returns `Outcome!(T, E)` where `T` is `fn`'s return type: the body's value,
or the scope's first cause.
*/
template withScope(alias fn, E = IoError)
{
    auto withScope(X)(ref X exec, ScopeOptions opts = ScopeOptions())
    if (isFiberExecutor!X)
        => runScope!(fn, E)(exec, Duration.max, opts, false);
}

/// ditto — with a deadline: "a deadline IS a cancel scope" (SPEC §8.3).
/// Expiry surfaces as `Cause.interrupt` with `InterruptKind.deadline`
/// (`outcome.error.isTimeout`).
template withDeadline(alias fn, E = IoError)
{
    auto withDeadline(X)(ref X exec, Duration timeout,
        ScopeOptions opts = ScopeOptions())
    if (isFiberExecutor!X && hasDeadlineTimer!X)
        => runScope!(fn, E)(exec, timeout, opts, false);
}

/**
Runs `fn(ref Scope)` for at most `limit`, also when the calling fiber is already
cancelled or is cancelled meanwhile: a last message to a peer, for example. Such
a cancellation waits, and is delivered at the first checkpoint after the return.
Unlike under `protect`, the operations of `fn` do end when the time is up.
*/
template withGrace(alias fn, E = IoError)
{
    auto withGrace(X)(ref X exec, Duration limit)
    if (isFiberExecutor!X && hasDeadlineTimer!X)
    {
        auto f = exec.currentContext();
        const depth = f.protectDepth, interrupted = f.interrupted;
        const reason = f.pendingInterrupt;
        auto by = f.interruptedBy;
        f.protectDepth = 0;
        f.interrupted = false;
        f.interruptedBy = null;
        scope (exit)
        {
            f.protectDepth = depth;
            if (interrupted)
            {
                f.pendingInterrupt = reason; // the first one wins
                // One that came meanwhile for the fiber itself is there to stay.
                if (!(f.interrupted && f.interruptedBy is null))
                    f.interruptedBy = by;
                f.interrupted = true;
            }
        }
        return runScope!(fn, E)(exec, limit, ScopeOptions.init, true);
    }
}

private template runScope(alias fn, E)
{
    auto runScope(X)(ref X exec, Duration timeout, ScopeOptions opts, bool shielded)
    {
        auto sc = Scope!(X, E)((() @trusted => &exec)(), opts);
        sc.node.isProtected = shielded;

        // The calling fiber joins the node for cancellation targeting;
        // membership is restored before the daemon reap.
        auto joiner = exec.currentContext();
        sc._joiner = joiner;
        auto outerNode = joiner.cancelContext;
        if (outerNode !is null)
        {
            outerNode.addChild(&sc.node);
            outerNode.removeFiber(joiner);
        }
        sc.node.addFiber(joiner);

        static if (hasDeadlineTimer!X)
            if (timeout != Duration.max)
                exec.armDeadline(&sc.node, timeout);

        alias T = typeof(fn(sc));

        // The joiner is the fiber running this frame, not a member to be
        // interrupted: it leaves the node before the join — and before a
        // defect's own cancellation sweep. An interrupt that this scope gave
        // it, by a cancellation, a failed child or a deadline, ends here.
        void restoreMembership()
        {
            if (joiner.cancelContext is &sc.node)
            {
                sc.node.removeFiber(joiner);
                if (outerNode !is null)
                    outerNode.addFiber(joiner);
            }
        }

        bool sweptByDeadline;
        bool unwound;

        void unwind()
        {
            if (unwound)
                return;
            unwound = true;

            restoreMembership();

            // The deadline stays armed through the join — it bounds a join
            // stuck on a wedged child.
            sc.joinPhase();

            static if (hasDeadlineTimer!X)
                exec.disarmDeadline(&sc.node); // synchronous severance

            if (outerNode !is null)
                outerNode.removeChild(&sc.node);

            // The node's own cause is the evidence that a deadline swept
            // this scope. Asking whether the *joiner* was interrupted
            // misses every expiry that lands during the join, where the
            // joiner is deliberately no longer a member.
            sweptByDeadline = sc.node.state == CancelContext.State.cancelling
                && sc.node.cause.kind == InterruptKind.deadline;
            sc.node.state = CancelContext.State.finished;
        }

        auto runBody()
        {
            // Direct initialization, never default-construct-then-assign: a
            // move-only or non-default-constructible T is a legitimate
            // scope result.
            static if (is(T == void))
                fn(sc);
            else
                auto value = fn(sc);

            unwind();

            // A deadline that swept the scope surfaces as its cause even
            // when no child recorded one.
            if (!sc._failed && sweptByDeadline)
                return outcomeErr!(T, E)(
                    Cause!E.fromInterrupt(Interrupt(InterruptKind.deadline)));
            if (sc._failed)
                return outcomeErr!(T, E)(sc._firstCause);
            static if (is(T == void))
                return outcomeOk!E();
            else
                return outcomeOk!E(move(value));
        }

        // Catching a `Throwable` is not `@safe`, and what is trusted below must
        // not hide what `fn` does: this call, which never happens, has the
        // compiler infer from `runBody` as well.
        if (false)
            cast(void) runBody();

        return (() @trusted {
            try
                return runBody();
            catch (Throwable t)
            {
                // A body defect must not skip the join/disarm/unlink: the
                // unwinding path used to leak the armed deadline (a second
                // use-after-free route) and leave dangling tree links. This is
                // an explicit handler rather than scope(exit) deliberately — an
                // Error unwinding a nothrow frame may elide scope(exit)/finally
                // cleanup, but a catch still runs.
                restoreMembership(); // before the sweep: see the note above
                sc.fail(Cause!E.fromDefect(t)); // cancelSiblings ends the children
                unwind();
                // The defect propagates only after the scope fully unwound: it
                // reaches the fiber shell and the outer scope's Cause.die
                // routing exactly once. (Deliberately not folded into the
                // returned Outcome — a failed assert in a body must not become
                // an ignorable Expected error.)
                static if (is(typeof(() nothrow { fn(sc); })))
                    // Only an `Error` leaves such a body, and saying so keeps the
                    // scope usable from `nothrow` code.
                    throw cast(Error) t;
                else
                    throw t;
            }
        })();
    }
}

/// Shields the current fiber (Eio's `Cancel.protect`, SPEC §8.2): inside
/// `fn`, cancellation only latches — in-flight ops finish, and the pending
/// interrupt is delivered at the first checkpoint after `fn` returns.
template protect(alias fn)
{
    auto protect(X)(ref X exec) if (isFiberExecutor!X)
    {
        auto f = exec.currentContext();
        ++f.protectDepth;
        scope (exit) --f.protectDepth;
        return fn();
    }
}

/// An explicit cancellation checkpoint for CPU-bound loops: `ECANCELED`
/// when an interrupt is pending. Every I/O verb is implicitly one.
IoResult!void checkCancellation(X)(ref X exec) if (isFiberExecutor!X)
{
    if (interruptRequested(*exec.currentContext()))
        return ioErr!void(ECANCELED, OpKind.none, IoErrorStage.submit,
            "scope cancelled");
    return ioOk();
}

// ── the M5 gate: the cancellation/timeout/shutdown matrix ───────────────────
// Axes: park type (I/O / join / timer) × cancel source (explicit / deadline /
// sibling failure / shutdown) × race outcome (cancel wins / completion wins)
// × protect (inside / outside). Driven against the live Sched, and SKIP-degrading
// wherever the selected backend cannot be created.
//
// NB the gate is `unittest`, not `linux` — see `schedOrSkip` in `sched.d`: the
// tests below are not Linux-specific, and it is what makes them portable.
version (unittest)
{
    import sparkles.event_horizon.sched : Sched, schedOrSkip;
}

@("scope.join.basicValueAndOrdering")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    int children;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawn(() { ++children; });
            sc.spawn(() { ++children; });
            return 42;
        })(s);
        assert(!outcome.hasError);
        assert(outcome.value == 42);
        assert(children == 2, "exit joins all children");
    });
    assert(!r.hasError);
}

@("scope.spawn.reportsFiberAdmission")
@safe
unittest
{
    import sparkles.event_horizon.sched : SchedOptions;

    Sched s;
    SchedOptions opts;
    opts.maxFibers = 2; // root plus one scope child
    schedOrSkip(s, opts);

    bool firstAccepted, secondAccepted;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            firstAccepted = sc.spawn(() {});
            secondAccepted = sc.spawn(() {});
        })(s);
        assert(outcome.hasError,
            "rejected spawn retains the scope's existing failure policy");
    });
    assert(!r.hasError);
    assert(firstAccepted && !secondAccepted,
        "callers can distinguish admission from ENOBUFS rejection");
}

/// The value lives as long as the child, or not at all when the spawn is
/// refused (networking.md EHN45).
@("scope.spawnWith.ownsItsValue")
@system unittest
{
    import sparkles.event_horizon.sched : SchedOptions;

    static struct Counted
    {
        uint* alive;
        @disable this(this);
        ~this() @safe nothrow @nogc
        {
            if (alive !is null)
                --*alive;
        }
    }

    Sched s;
    SchedOptions options;
    options.maxFibers = 2; // the root and one child
    schedOrSkip(s, options);
    uint alive;
    uint ran;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            foreach (i; 0 .. 2)
            {
                ++alive;
                const taken = sc.spawnWith(Counted(&alive), (ref Counted c) { ++ran; });
                assert(taken == (i == 0));
                assert(alive == 1, "the refused value is gone, the child's is not");
            }
        })(s);
        assert(outcome.hasError);
    });
    assert(!r.hasError);
    assert(alive == 0 && ran == 1);
}

@("scope.siblingFailure.cancelsIoPark")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    int siblingErrno;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawn(() {
                // Parked on a one-minute timer: only the sibling's failure
                // sweep can end this quickly (cancel-wins race).
                auto slept = sleep(s, 1.minutes);
                assert(slept.hasError);
                siblingErrno = slept.error.code;
            });
            sc.spawn(() {
                sc.fail(Cause!IoError.fromFailure(
                    ioError(5, OpKind.none, IoErrorStage.completion, "boom")));
            });
        })(s);
        assert(outcome.hasError);
        assert(outcome.error.kind == Cause!IoError.Kind.fail);
        assert(outcome.error.failure.code == 5);
    });
    assert(!r.hasError);
    assert(siblingErrno == ECANCELED,
        "the sibling's in-flight op must observe -ECANCELED");
}

@("scope.explicitCancel.interruptsChildren")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    bool childInterrupted;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawn(() {
                childInterrupted = sleep(s, 1.minutes).hasError;
            });
            sc.cancel(Interrupt(InterruptKind.shutdown));
        })(s);
        // An explicit cancel is a request, not a failure (Eio): the scope's
        // own outcome stays ok unless someone recorded a cause.
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(childInterrupted);
}

/// A scope's cancellation ends with it, whether it was asked for or came from a
/// failed child, and whether the body saw it or not. One that was meant for the
/// fiber, or for a scope outside, goes on.
@("scope.cancel.endsWithItsScope")
@safe
unittest
{
    import core.time : minutes, msecs;
    import sparkles.event_horizon.cause : interruptFiber;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.cancel();
            assert(checkCancellation(s).hasError);
        })(s);
        assert(!checkCancellation(s).hasError, "after an explicit cancellation");

        auto failed = withScope!((ref sc) {
            sc.spawn(() { sc.fail(Cause!IoError.fromFailure(ioError(5))); });
            assert(sleep(s, 1.minutes).hasError);
        })(s);
        assert(failed.hasError);
        assert(!sleep(s, 1.msecs).hasError, "after a child failed");

        cast(void) withScope!((ref sc) {
            sc.cancel();
            withScope!((ref inner) { assert(checkCancellation(s).hasError); })(s);
            assert(checkCancellation(s).hasError, "the scope outside is still cancelled");
        })(s);
        assert(!checkCancellation(s).hasError);

        foreach (first; [true, false])
        {
            auto outcome = withScope!((ref outer) {
                outer.spawn(() {
                    auto self = s.currentContext();
                    void direct() @trusted
                        => interruptFiber(self, Interrupt(InterruptKind.shutdown));
                    cast(void) withScope!((ref sc) {
                        if (first)
                            direct();
                        sc.cancel();
                        if (!first)
                            direct();
                    })(s);
                    assert(checkCancellation(s).hasError, "it was meant for the fiber");
                });
            })(s);
            assert(!outcome.hasError);
        }
    });
    assert(!r.hasError);
}

/// A daemon is asked to end while a scope of its own is being cancelled. It hears
/// of it when it comes back from there, and does not serve for ever.
@("scope.daemon.reapedDuringItsOwnCancellation")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    uint rounds;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawnDaemon(() {
                while (!checkCancellation(s).hasError)
                {
                    ++rounds;
                    cast(void) withScope!((ref own) {
                        own.cancel();
                        // The scope around ends meanwhile and reaps its daemons.
                        foreach (_; 0 .. 5)
                            s.yieldNow();
                    })(s);
                }
            });
            s.yieldNow();
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError && rounds == 1);
}

@("scope.deadline.timesOutAndDisarms")
@safe
unittest
{
    import core.time : MonoTime, minutes, msecs, seconds;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // Expiry: the joiner's own park is swept (the body counts as a
        // member) and the outcome is the timeout cause.
        const before = MonoTime.currTime;
        auto slow = withDeadline!((ref sc) {
            cast(void) sleep(s, 1.minutes);
        })(s, 10.msecs);
        assert(slow.hasError);
        assert(slow.error.isTimeout);
        assert(MonoTime.currTime - before < 10.seconds);

        // Disarm: a fast body under a long deadline stays clean.
        auto fast = withDeadline!((ref sc) => 7)(s, 1.minutes);
        assert(!fast.hasError && fast.value == 7);
    });
    assert(!r.hasError);
}

@("scope.deadline.expiryRacesScopeExit")
@safe
unittest
{
    import core.time : MonoTime, usecs;

    Sched s;
    schedOrSkip(s);

    // Bodies that finish right around their own deadline, in a tight loop
    // on one fiber stack: both orderings must be clean — a value or a
    // timeout, never corruption. (The retired kernel-timer design let a
    // queued expiry outlive the disarm and sweep the NEXT iteration's node
    // in the same stack slot.)
    auto r = s.run(() {
        foreach (i; 0 .. 200)
        {
            const spin = ((i % 40) * 25).usecs; // 0 .. ~1 ms spread
            auto o = withDeadline!((ref sc) {
                const until = MonoTime.currTime + spin;
                while (MonoTime.currTime < until)
                    s.yieldNow();
                return 1;
            })(s, 500.usecs);
            assert(!o.hasError || o.error.isTimeout);
            if (!o.hasError)
                assert(o.value == 1);
        }
    });
    assert(!r.hasError);
}

@("scope.deadline.parkGatedByClampAlone")
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;
    import sparkles.event_horizon.channel : Channel;

    Sched s;
    schedOrSkip(s);

    // A fiber parked on a channel with NOTHING in flight and no waker: the
    // armed deadline is the only wait source, so the tick must sleep the
    // clamp out itself (runOnce reports drained instantly on an empty
    // slab) — and run()'s deadlock assert must accept the state.
    Channel!(int, 2) ch;
    const before = MonoTime.currTime;
    auto r = s.run(() {
        auto o = withDeadline!((ref sc) {
            cast(void) ch.take(s); // parks: nothing ever puts
        })(s, 30.msecs);
        assert(o.hasError && o.error.isTimeout);
    });
    assert(!r.hasError);
    const elapsed = MonoTime.currTime - before;
    assert(elapsed >= 25.msecs, "the deadline actually gated the park");
    assert(elapsed < 5.seconds, "bounded: no deadlock, no unbounded wait");
}

@("scope.deadline.firesUnderContinuouslyReadyFibers")
@safe
unittest
{
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);

    // A body that never parks on the ring — only the tick's entry sweep
    // can deliver its deadline; without it this loop never ends.
    auto r = s.run(() {
        auto o = withDeadline!((ref sc) {
            while (!interruptRequested(*s.currentContext()))
                s.yieldNow();
        })(s, 20.msecs);
        assert(o.hasError && o.error.isTimeout);
    });
    assert(!r.hasError);
}

@("scope.deadline.nestedEarliestFires")
@safe
unittest
{
    import core.time : minutes, msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    // Two concurrently armed deadlines: the inner (earlier) fires; the
    // outer disarms clean and keeps its value.
    auto r = s.run(() {
        auto outer = withDeadline!((ref o) {
            auto inner = withDeadline!((ref i) {
                cast(void) sleep(s, 1.minutes);
            })(s, 10.msecs);
            assert(inner.hasError && inner.error.isTimeout);
            return 5;
        })(s, 1.minutes);
        assert(!outer.hasError && outer.value == 5);
    });
    assert(!r.hasError);
}

@("scope.deadline.hugeFiniteTimeoutDoesNotWrap")
@safe
unittest
{
    import core.time : Duration, msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        auto o = withDeadline!((ref sc) {
            cast(void) sleep(s, 2.msecs);
            return 3;
        })(s, Duration.max - 1.msecs);
        assert(!o.hasError && o.value == 3,
            "a huge finite timeout saturates instead of wrapping into the past");
    });
    assert(!r.hasError);
}

@("scope.deadline.zeroTickNonBlockingAndStopSurfaces")
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;
    import sparkles.event_horizon.channel : Channel;
    import sparkles.event_horizon.loop : RunStatus;

    Sched s;
    schedOrSkip(s);

    Channel!(int, 2) ch;
    bool bodyEnded;
    assert(!s.spawn(() {
        cast(void) withDeadline!((ref sc) {
            cast(void) ch.take(s);
        })(s, 30.seconds);
        bodyEnded = true;
    }).hasError);

    // First tick runs the fiber to its park; the deadline is now armed and
    // nothing is in flight.
    cast(void) s.tick(Duration.zero);

    // tick(0) — the default — must stay non-blocking even though the armed
    // deadline is the only wait source.
    const before = MonoTime.currTime;
    cast(void) s.tick(Duration.zero);
    assert(MonoTime.currTime - before < 5.seconds, "tick(0) did not sleep");

    // stop() surfaces promptly through the sleep arm (the zero-time probe
    // runs before any sleep).
    s.loop.stop();
    const b2 = MonoTime.currTime;
    auto st = s.tick(25.seconds);
    assert(st.hasValue && st.value == RunStatus.stopped);
    assert(MonoTime.currTime - b2 < 5.seconds, "stop preempted the sleep");

    // Unwind: wake the parked taker via close (no ring involved), then let
    // the fiber finish so destroy()'s contracts hold.
    ch.close();
    while (s.liveFibers > 0)
        cast(void) s.tick(Duration.zero);
    assert(bodyEnded);
}

@("scope.deadline.firesAcrossASingleYield")
@safe
unittest
{
    import core.time : MonoTime, msecs;

    Sched s;
    schedOrSkip(s);

    // CPU work past the deadline, then exactly one yieldNow: the fiber is
    // re-dequeued inside the same resume budget, so a tick that swept only
    // at entry (and after the backend wait) never noticed the expiry and
    // the scope returned success.
    auto r = s.run(() {
        auto o = withDeadline!((ref sc) {
            const until = MonoTime.currTime + 20.msecs;
            while (MonoTime.currTime < until)
            {
            }
            s.yieldNow();
            return 7;
        })(s, 5.msecs);
        assert(o.hasError && o.error.isTimeout,
            "an expiry observed between two resumes must still time out");
    });
    assert(!r.hasError);
}

@("scope.deadline.expiresDuringTheJoin")
@safe
unittest
{
    import core.time : minutes, msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    // The body returns immediately; the join waits on a long-sleeping
    // child, and the deadline expires there. The joiner has already left
    // the node by then, so "was the joiner interrupted?" is the wrong
    // question — the node's own cause is the evidence.
    bool childInterrupted;
    auto r = s.run(() {
        auto o = withDeadline!((ref sc) {
            sc.spawn(() { childInterrupted = sleep(s, 1.minutes).hasError; });
            return 7;
        })(s, 10.msecs);
        assert(o.hasError && o.error.isTimeout,
            "a deadline that bounds the join must surface as the outcome");
    });
    assert(!r.hasError);
    assert(childInterrupted, "and it did cancel the child");
}

@("scope.result.moveOnlyUnassignable")
@safe
unittest
{
    import core.time : minutes;

    // Move-only and non-assignable — the shape a scope body legitimately
    // returns (an owning handle). (`@disable this()` is a separate matter:
    // `expected`'s payload union cannot hold a non-default-constructible
    // value, so `Outcome!T` rejects it independently of this code.)
    static struct Answer
    {
        int v;
        @disable this(this);
        @disable void opAssign(Answer);
    }

    Sched s;
    schedOrSkip(s);

    // The body's result is direct-initialized, never default-constructed
    // and then assigned.
    auto r = s.run(() {
        auto o = withDeadline!((ref sc) => Answer(42))(s, 1.minutes);
        assert(!o.hasError && o.value.v == 42);
        auto p = withScope!((ref sc) => Answer(7))(s);
        assert(!p.hasError && p.value.v == 7);
    });
    assert(!r.hasError);
}

@("scope.defect.doesNotPoisonTheCatchingCaller")
@safe
unittest
{
    import core.time : minutes;

    Sched s;
    schedOrSkip(s);

    // The scope cancels itself to end its children when the body throws.
    // That interrupt is internal bookkeeping: a caller that catches the
    // defect must not find its own next checkpoint cancelled.
    bool poisoned = true;
    auto r = s.run(() {
        try
            cast(void) withDeadline!((ref sc) {
                throw new Exception("boom");
            })(s, 1.minutes);
        catch (Exception e)
        {
        }
        poisoned = checkCancellation(s).hasError;
    });
    assert(!r.hasError);
    assert(!poisoned,
        "a scope's own defect sweep must not latch on the calling fiber");
}

@("scope.defect.bodyThrowStillJoinsAndDisarms")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    // A body defect inside a deadline scope with a parked child: the old
    // unwind skipped the join, the disarm, and the unlink (leaking the
    // armed node — a second use-after-free route). Now the child is
    // cancelled and joined, the node disarmed (destroy()'s contract
    // asserts the armed list is empty at teardown), and the defect still
    // reaches the outer scope as Cause.die exactly once.
    bool childInterrupted;
    auto r = s.run(() {
        auto outcome = withScope!((ref outer) {
            outer.spawn(() {
                cast(void) withDeadline!((ref sc) {
                    sc.spawn(() {
                        childInterrupted = sleep(s, 1.minutes).hasError;
                    });
                    throw new Exception("body defect");
                })(s, 1.minutes);
            });
        })(s);
        assert(outcome.hasError);
        assert(outcome.error.kind == Cause!IoError.Kind.die);
        assert(outcome.error.defect.msg == "body defect");
    });
    assert(!r.hasError);
    assert(childInterrupted, "the defect cancelled and joined the child");
}

@("scope.nothrowNogc")
@system unittest
{
    import core.time : msecs, seconds;
    import sparkles.event_horizon.io : sleep;

    // What an operation built on a scope may promise its caller (HX3).
    static uint work(ref Sched s) @system nothrow @nogc
    {
        static struct Child
        {
            Sched* s;
            uint* done;

            void run() nothrow @nogc
            {
                cast(void) sleep(*s, 1.msecs);
                ++*done;
            }
        }

        uint done;
        auto outcome = withDeadline!((ref sc) {
            sc.spawnWith(Child(&s, &done), (ref Child c) nothrow @nogc { c.run(); });
            cast(void) sleep(s, 5.msecs);
            scope void delegate() nothrow @nogc last = () { ++done; };
            sc.onExit(last);
        })(s, 10.seconds);
        return outcome.hasError ? 0 : done;
    }

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() { assert(work(s) == 2); });
    assert(!r.hasError);
}

@("scope.safety.isThatOfTheBody")
@safe
unittest
{
    import core.time : seconds;

    static void danger() @system {}

    static assert(__traits(compiles, (ref Sched s) @safe nothrow @nogc {
        cast(void) withScope!((ref sc) {})(s);
        cast(void) withDeadline!((ref sc) {})(s, 1.seconds);
    }));
    static assert(!__traits(compiles, (ref Sched s) @safe {
        cast(void) withScope!((ref sc) { danger(); })(s);
    }));
    static assert(!__traits(compiles, (ref Sched s) @safe {
        cast(void) withDeadline!((ref sc) { danger(); })(s, 1.seconds);
    }));
}

@("scope.race.completionWins")
@safe
unittest
{
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            JoinHandle!int h;
            sc.fork(h, () {
                cast(void) sleep(s, 1.msecs);
                return ioOk(99);
            });
            // Let the child finish, then cancel: completion won the race.
            cast(void) sleep(s, 30.msecs);
            sc.cancel();
            auto joined = h.join(s);
            assert(!joined.hasError, "a completed fork is untouched by cancel");
            assert(joined.value == 99);
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
}

@("scope.race.cancelWinsAtJoinPark")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            JoinHandle!int h;
            sc.fork(h, () {
                auto slept = sleep(s, 1.minutes);
                assert(slept.hasError); // swept below
                return ioErr!int(slept.error);
            });
            sc.cancel();
            // The join itself is uncancellable; it collects the interrupt.
            auto joined = h.join(s);
            assert(joined.hasError);
            assert(joined.error.kind == Cause!IoError.Kind.interrupt,
                "latching is authoritative over the swallowed ECANCELED");
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
}

@("scope.protect.shieldsInFlightOp")
@safe
unittest
{
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    bool sleptCleanly, sawPendingInterrupt;
    auto r = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                cast(void) protect!(() {
                    // Cancelled while shielded: the op must run to
                    // completion (cancel only latches).
                    sleptCleanly = !sleep(s, 10.msecs).hasError;
                    return 0;
                })(s);
                // First checkpoint after the shield: delivery.
                sawPendingInterrupt = checkCancellation(s).hasError;
            });
            sc.cancel();
        })(s);
    });
    assert(!r.hasError);
    assert(sleptCleanly, "protect lets the in-flight op finish");
    assert(sawPendingInterrupt, "the latched interrupt lands after the shield");
}

/// A grace period ends at its limit and not at the cancellation that it outlives.
@("scope.withGrace.outlivesTheCancellation")
@safe
unittest
{
    import core.time : minutes, msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    // Cancelled before the grace period, or in the middle of it.
    foreach (before; [true, false])
    {
        uint checks;
        auto r = s.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawn(() {
                    if (before)
                        assert(sleep(s, 1.minutes).hasError);
                    auto finished = withGrace!((ref inner) => !sleep(s, 5.msecs).hasError)(s, 1.minutes);
                    assert(finished.value, "its operations go on");
                    assert(checkCancellation(s).hasError, "the cancellation comes afterwards");
                    auto stuck = withGrace!((ref inner) => sleep(s, 1.minutes).hasError)(s, 5.msecs);
                    assert(stuck.error.isTimeout);
                    assert(checkCancellation(s).hasError);
                    ++checks;
                });
                cast(void) sleep(s, 1.msecs);
                sc.cancel();
            })(s);
        });
        assert(!r.hasError && checks == 1);
    }
}

/// Without a cancellation it is a deadline like any other.
@("scope.withGrace.leavesNothingBehind")
@safe
unittest
{
    import core.time : minutes, msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto stuck = withGrace!((ref sc) => sleep(s, 1.minutes).hasError)(s, 2.msecs);
        assert(stuck.error.isTimeout);
        assert(!checkCancellation(s).hasError);
        cast(void) protect!(() {
            assert(withGrace!((ref sc) => sleep(s, 1.minutes).hasError)(s, 2.msecs).hasError);
            return 0;
        })(s);
        assert(!sleep(s, 1.msecs).hasError);
    });
    assert(!r.hasError);
}

/// A daemon is reaped wherever it waits, also inside a scope of its own.
@("scope.daemons.reapedInsideTheirOwnScope")
@safe
unittest
{
    import core.time : minutes, MonoTime, msecs, seconds;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    const before = MonoTime.currTime;
    auto r = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawnDaemon(() {
                cast(void) withDeadline!((ref inner) { cast(void) sleep(s, 3.seconds); })(s, 1.minutes);
            });
            assert(!sleep(s, 2.msecs).hasError); // until it waits
        })(s);
    });
    assert(!r.hasError);
    assert(MonoTime.currTime - before < 1.seconds);
}

@("scope.daemons.reapedAtExit")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    bool daemonInterrupted, workerRan;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawnDaemon(() {
                daemonInterrupted = sleep(s, 1.minutes).hasError;
            });
            sc.spawn(() { workerRan = true; });
        })(s);
        assert(!outcome.hasError, "daemon reaping is not a failure");
    });
    assert(!r.hasError);
    assert(workerRan);
    assert(daemonInterrupted, "daemons are reaped once only daemons remain");
}

@("scope.defect.becomesCauseDie")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.spawn(() @trusted { throw new Exception("logic bug"); });
        })(s);
        assert(outcome.hasError);
        assert(outcome.error.kind == Cause!IoError.Kind.die);
        assert(outcome.error.defect.msg == "logic bug");
    })
    ;
    assert(!r.hasError);
}

@("scope.nested.outerCancelReachesInnerChildren")
@safe
unittest
{
    import core.time : minutes;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    bool innerInterrupted;
    auto r = s.run(() {
        cast(void) withScope!((ref outer) {
            outer.spawn(() {
                cast(void) withScope!((ref inner) {
                    inner.spawn(() {
                        innerInterrupted = sleep(s, 1.minutes).hasError;
                    });
                })(s);
            });
            outer.cancel();
        })(s);
    });
    assert(!r.hasError);
    assert(innerInterrupted, "cancellation recurses through nested scopes");
}

@("scope.onExit.lifoUnderShield")
@system
unittest
{
    Sched s;
    schedOrSkip(s);

    int[2] order;
    size_t i;
    auto r = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.onExit(() nothrow @nogc { order[i++] = 1; });
            sc.onExit(() nothrow @nogc { order[i++] = 2; });
            sc.cancel(); // hooks still run, shielded
        })(s);
    });
    assert(!r.hasError);
    assert(i == 2 && order[0] == 2 && order[1] == 1, "LIFO");
}

// ── shielded children (SPEC §8.2): owner-ended, join-counted ────────────────

@("scope.shielded.scopeCancelDoesNotReachItButTheOwnerEndsIt")
@system
unittest
{
    import core.time : seconds;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    // The shield node lives on the OWNER's frame, outside the scope.
    CancelContext shield;
    shield.isProtected = true;
    FiberContext* worker;
    int workerErrno = -1;
    bool sweptBody, sweptWorker;
    auto r = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.node.addChild(&shield);
            assert(sc.spawnShielded(() {
                worker = s.currentContext();
                auto slept = sleep(s, 10.seconds);
                workerErrno = slept.hasError ? slept.error.code : 0;
            }, &shield));
            s.yieldNow(); // the worker parks on its timer
            sc.cancel(); // the ordinary sweep: the body, not the shield
            sweptBody = s.currentContext().interrupted;
            sweptWorker = worker.interrupted;
            // The owner ends its workers at its terminal boundary.
            cancelTree(&shield, Interrupt(InterruptKind.cancelled));
        })(s);
    });
    assert(!r.hasError);
    assert(sweptBody, "the sweep reached the body as usual");
    assert(!sweptWorker, "the scope's own sweep stopped at the shield");
    assert(workerErrno == ECANCELED, "the owner's cancelTree ended the worker");
    assert(shield.fiberCount == 0 && shield.firstFiber is null,
        "the worker left the node it actually ran under");
}

@("scope.shielded.siblingDefectAndOuterDeadlineStopAtTheShield")
@system
unittest
{
    import core.time : MonoTime, msecs, seconds;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    CancelContext shield;
    shield.isProtected = true;
    bool workerInterruptedBySweep, workerInterruptedByDeadline;
    int workerErrno = -1;
    FiberContext* worker;
    const started = MonoTime.currTime;
    auto r = s.run(() {
        auto outcome = withDeadline!((ref sc) {
            sc.node.addChild(&shield);
            assert(sc.spawnShielded(() {
                worker = s.currentContext();
                auto slept = sleep(s, 10.seconds);
                workerErrno = slept.hasError ? slept.error.code : 0;
            }, &shield));
            sc.spawn(() { throw new Exception("sibling defect"); });
            // The defect's sweep lands on the body at this checkpoint …
            cast(void) sleep(s, 10.seconds);
            workerInterruptedBySweep = worker.interrupted;
            // … and the deadline, when it fires, must not reach the worker
            // either: only the owner ends it.
            cast(void) sleep(s, 10.seconds); // returns at once: latched
            workerInterruptedByDeadline = worker.interrupted;
            cancelTree(&shield, Interrupt(InterruptKind.cancelled));
        })(s, 50.msecs);
        assert(outcome.hasError && outcome.error.kind == Cause!IoError.Kind.die,
            "the sibling's defect is the scope's first cause");
    });
    assert(!r.hasError);
    assert(!workerInterruptedBySweep && !workerInterruptedByDeadline);
    assert(workerErrno == ECANCELED);
    assert(MonoTime.currTime - started < 5.seconds,
        "the owner ended the worker; nothing waited out a timer");
    assert(shield.fiberCount == 0);
}

@("scope.shielded.joinWaitsForTheOwnerToEndIt")
@system
unittest
{
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);

    // No owner action at all: the shielded worker finishes on its own, and
    // the join waits for it exactly like any member.
    CancelContext shield;
    shield.isProtected = true;
    bool workerDone;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.node.addChild(&shield);
            assert(sc.spawnShielded(() {
                cast(void) sleep(s, 20.msecs);
                workerDone = true;
            }, &shield));
        })(s);
        assert(!outcome.hasError);
        assert(workerDone, "the scope did not exit before its shielded member");
    });
    assert(!r.hasError);
    assert(shield.fiberCount == 0);
}

@("scope.shielded.admissionFailureRecordsEnobufs")
@system
unittest
{
    import core.stdc.errno : ENOBUFS;
    import sparkles.event_horizon.sched : SchedOptions;

    // One fiber slot: the root. A shielded spawn cannot be admitted, and
    // the scope records the same ENOBUFS failure an ordinary spawn would.
    Sched s;
    SchedOptions opts;
    opts.maxFibers = 1;
    schedOrSkip(s, opts);

    CancelContext shield;
    shield.isProtected = true;
    bool admitted = true;
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            sc.node.addChild(&shield);
            admitted = sc.spawnShielded(() {}, &shield);
        })(s);
        assert(outcome.hasError && outcome.error.kind == Cause!IoError.Kind.fail
            && outcome.error.failure.code == ENOBUFS);
    });
    assert(!r.hasError);
    assert(!admitted);
}
