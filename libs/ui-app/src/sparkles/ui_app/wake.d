/**
A host's wake from other threads (`HST23`).

An application with work of its own, such as a network client on another thread, puts
what it has where its frame looks, and then raises the host's $(LREF WakeSignal). The
loop sleeps until then, and the next frame pass finds it:

---
// any thread                      // the application's frame
queue.put(update);                 foreach (u; queue.takeAll)
signal.raise();                        apply(u);
---

The signal is level-triggered: it stays raised until a frame pass begins. So a raise
before the loop sleeps, while it sleeps and while the application empties its queue each
lead to one more pass, and a thousand raises before a pass lead to one.
*/
module sparkles.ui_app.wake;

import core.atomic : atomicExchange, atomicLoad, atomicStore;

import sparkles.base.sync : Mutex;

/**
Wakes one host's loop. Get it from `host.wakeSignal` on the loop's thread and keep it as
long as you like: once the loop has ended, a raise does nothing.
*/
final class WakeSignal
{
    /// Interrupts the loop's wait. It is called with the signal's lock.
    alias Wake = void delegate() nothrow @nogc @system;

    private shared bool _raised;
    private bool _noted;
    private Mutex _lock;
    private Wake _wake;
    private bool _isAttached;
    private shared ulong _wakes;

    /// Makes a frame pass due. Callable from any thread; it does not wait for the pass.
    void raise() @trusted nothrow @nogc
    {
        // Who finds it raised has a pass coming that begins after this.
        if (atomicExchange(&_raised, true))
            return;
        auto g = _lock.guard();
        if (_wake is null)
            return;
        atomicStore(_wakes, atomicLoad(_wakes) + 1);
        _wake();
    }

    /// Whether a pass is due that has not begun.
    bool isRaised() const @trusted nothrow @nogc => atomicLoad(_raised);

    /// Whether the loop notices a raise at once, or comes around often enough by itself.
    /// Where it does not, as in a blocking terminal loop, the application asks for
    /// timed wakes (`wakeIn`) instead.
    bool isAttached() @trusted nothrow @nogc
    {
        auto g = _lock.guard();
        return _isAttached;
    }

    /// How often the loop's wait was interrupted.
    ulong wakes() const @trusted nothrow @nogc => atomicLoad(_wakes);

    // What follows is for the loop that owns the host, on its thread.

    /// The loop has begun. `wake` is null for one that runs at a fixed rate.
    void attach(Wake wake) @trusted nothrow @nogc
    {
        auto g = _lock.guard();
        _isAttached = true;
        _wake = wake;
        if (_wake !is null && isRaised)
            _wake();
    }

    /// The loop ends. After this has returned, nobody is in `wake` and nobody calls it.
    void detach() @trusted nothrow @nogc
    {
        auto g = _lock.guard();
        _isAttached = false;
        _wake = null;
    }

    /// A frame pass begins: what was put before is for this one, and a raise from now on
    /// for the next.
    void beginPass() @trusted pure nothrow @nogc
    {
        _noted = false;
        atomicStore(_raised, false);
    }

    /// Whether the loop has to arrange a pass. It is so once for each: a window that is
    /// hidden has its pass when it is shown, and is not woken again until then.
    bool isDue() const @trusted nothrow @nogc => isRaised && !_noted;

    /// ditto — and takes note of it.
    bool takeDue() @trusted nothrow @nogc
    {
        const due = isDue;
        _noted |= due;
        return due;
    }
}

@("ui_app.wake.aBurstIsOneWakeAndADrainMissesNothing")
@system nothrow unittest
{
    auto signal = new WakeSignal;
    uint woken;
    signal.raise(); // before the loop runs
    signal.attach(() nothrow @nogc { ++woken; });
    assert(woken == 1 && signal.isDue);
    foreach (_; 0 .. 1000)
        signal.raise();
    assert(woken == 1, "a burst");
    assert(signal.takeDue && !signal.takeDue, "one pass for it");
    signal.beginPass();
    assert(!signal.isRaised);
    signal.raise(); // while the application empties its queue
    assert(woken == 2 && signal.isDue, "the next pass");
    signal.detach();
    signal.beginPass();
    signal.raise();
    assert(woken == 2 && !signal.isAttached, "nobody is called after the loop's end");
}

@("ui_app.wake.noRaiseIsLostBetweenThreads")
@system unittest
{
    import core.atomic : atomicOp;
    import core.thread : Thread;
    import core.time : MonoTime, seconds;

    import sparkles.base.sync : AutoResetEvent, WaitStatus;

    // Each item is put and then raised for. The reader sleeps without a deadline of its
    // own, so an item that is missed stays.
    enum writers = 4, items = 20_000;
    auto signal = new WakeSignal;
    AutoResetEvent sleeping;
    shared uint put;
    signal.attach(() nothrow @nogc { sleeping.set(); });
    Thread[writers] threads;
    foreach (ref t; threads)
    {
        t = new Thread({
            foreach (_; 0 .. items)
            {
                atomicOp!"+="(put, 1);
                signal.raise();
            }
        });
        t.start();
    }
    uint seen, passes;
    while (seen < writers * items)
    {
        if (!signal.isDue)
            assert(sleeping.waitUntil(MonoTime.currTime + 20.seconds) == WaitStatus.ok, "a raise was lost");
        signal.beginPass();
        seen = atomicLoad(put);
        ++passes;
    }
    foreach (t; threads)
        t.join();
    assert(signal.wakes <= passes + 1);
    signal.detach();
}

@("ui_app.wake.theLoopMayEndWhileOthersRaise")
@system unittest
{
    import core.thread : Thread;

    foreach (_; 0 .. 200)
    {
        auto signal = new WakeSignal;
        shared bool isOver, isDone;
        signal.attach(() nothrow @nogc { assert(!atomicLoad(isOver), "called after detach"); });
        auto t = new Thread({
            while (!atomicLoad(isDone))
            {
                signal.raise();
                signal.beginPass();
            }
        });
        t.start();
        Thread.yield();
        signal.detach();
        atomicStore(isOver, true);
        signal.raise();
        atomicStore(isDone, true);
        t.join();
    }
}
