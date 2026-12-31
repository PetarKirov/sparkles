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
import core.time : Duration, MonoTime, msecs;

import sparkles.event_horizon.capability : isCapability, isTimedWaker, ParkResult;
import sparkles.event_horizon.errors : IoErrorStage, IoResult, OpKind, ioErr, ioOk;

/// The clock capability concept — the exact expressions callers write.
enum bool isClock(C) = isCapability!C && C.capName == "clock"
    && __traits(compiles, (ref C c) {
        MonoTime t = c.now();
        IoResult!void r = c.sleep(1.msecs);
    });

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
