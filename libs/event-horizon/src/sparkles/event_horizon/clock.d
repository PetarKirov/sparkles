/**
The clock capability (SPEC §10.3): the `isClock` concept and `TestClock`,
the canonical handler-swap witness — any function generic over its clock
runs unmodified under virtual time. The live ring-backed clock joins the
loop-side `live` module in M9.

$(B Effects-side module): no ring imports; fibers park through the
`isWaker` seam.
*/
module sparkles.event_horizon.clock;

import core.stdc.errno : ECANCELED;
import core.time : Duration, hnsecs, MonoTime, msecs;

import sparkles.event_horizon.capability : isCapability, isTimedWaker, ParkResult;
import sparkles.event_horizon.errors : IoErrorStage, IoResult, OpKind, ioErr, ioOk;

/// The clock capability concept — the exact expressions callers write.
enum bool isClock(C) = isCapability!C && C.capName == "clock"
    && __traits(compiles, (ref C c) {
        MonoTime t = c.now();
        IoResult!void r = c.sleep(1.msecs);
    });

/**
How long it is from `now` to `until`: zero if that has passed, and `Duration.max` for
`MonoTime.max`. Every other result is long enough.

A clock can count in smaller steps than a `Duration`, as that of macOS does, and then
`until - now` is too short. Who waits for so long looks again before the time, and with a
clock that stands still meanwhile, such as $(LREF TestClock), for ever.
*/
Duration timeUntil(MonoTime until, MonoTime now) @safe pure nothrow @nogc
{
    if (until <= now)
        return Duration.zero;
    if (until == MonoTime.max)
        return Duration.max;
    const left = until - now;
    return now + left < until ? left + hnsecs(1) : left;
}

///
@("clock.timeUntil")
@system nothrow @nogc unittest
{
    static MonoTime at(long ticks) @trusted
    {
        MonoTime time;
        *cast(long*) &time = ticks;
        return time;
    }

    const start = at(1_000_003);
    assert(timeUntil(start + 5.msecs, start) == 5.msecs);
    assert(timeUntil(start, start) == Duration.zero && timeUntil(at(1), start) == Duration.zero);
    assert(timeUntil(MonoTime.max, start) == Duration.max);
    foreach (ticks; 1 .. 1000)
    {
        const left = timeUntil(at(1_000_003 + ticks), start);
        assert(left > Duration.zero && start + left >= at(1_000_003 + ticks));
    }
}

/**
Virtual, deterministic time. `sleep` parks the calling task through the
waker seam; `advance` wakes due sleepers in deadline order (FIFO among
equals). The determinism contract (ZIO's TestClock lesson): let running
fibers reach quiescence — parked on `sleep` — before advancing, or the wake
set is racy; `testing.advanceAndSettle` packages that discipline.

The time itself belongs to the executor behind `W`, so every copy of a clock,
the simulated network and the executor's deadlines agree on it.
*/
struct TestClock(W)
if (isTimedWaker!W)
{
    enum string capName = "clock";

    /// Constructs over the executor's park/wake view.
    this(W waker) @safe nothrow @nogc
    {
        _waker = waker;
    }

    /// Current virtual time (starts at `MonoTime.zero`).
    MonoTime now() scope const @safe pure nothrow @nogc => _waker.now();

    /// Parks the calling task until virtual time reaches `now + d`. Like the
    /// live clock's, a sleep ends with `ECANCELED` when its scope is cancelled.
    IoResult!void sleep(Duration d) scope @trusted nothrow
    {
        if (d <= Duration.zero)
            return ioOk();
        auto h = _waker.prepare();
        _waker.wakeAt(h, now + d);
        if (_waker.park(h) == ParkResult.woken)
            return ioOk();
        _waker.withdraw(h);
        return ioErr!void(ECANCELED, OpKind.timeout, IoErrorStage.completion,
            "sleep interrupted");
    }

    /// Advances virtual time by `d`, waking sleepers and firing deadlines that
    /// are due, in order of their instants.
    void advance(Duration d) scope @trusted nothrow
    {
        _waker.advance(d);
    }

    /// Advances exactly to the next pending instant; `false` if none.
    bool advanceToNext() scope @trusted nothrow
        => _waker.advanceToNext();

    /// Handles that wait for an instant (a quiescence probe for test drivers).
    size_t pendingSleepers() scope const @safe pure nothrow @nogc
        => _waker.pendingWakes;

private:
    W _waker;
}
