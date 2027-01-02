/**
The event loop of the Rex client. One thread carries every connection of the
program, each as fibers, so an idle connection costs no wake-ups and a slow one
delays no other.
*/
module sparkles.rex.loop;

import core.thread : Thread;
import core.time : Duration, MonoTime, seconds;
import std.conv : text;

import sparkles.base.logger : error;
import sparkles.base.sync : AutoResetEvent, Condition, ManualResetEvent, Mutex, WaitStatus;
import sparkles.event_horizon.connector : AnyAddress;
import sparkles.event_horizon.errors : IoError;
import sparkles.event_horizon.sched : Sched, SchedOptions;
import sparkles.event_horizon.scope_ : Scope, withScope;
import sparkles.http.client : HttpClient, systemRow, withHttpClient;

import sparkles.rex.errors : RexError, RexErrorKind;

import sparkles.test_runner.attributes : serial;

/// The HTTP client that Rex's connections begin with.
alias RexClient = HttpClient!(Sched, typeof(systemRow(*cast(Sched*) null)), AnyAddress);

/// Something that runs on a loop: a tree of fibers that ends as a whole.
final class RexTask
{
    private RexLoop _loop;
    private void delegate(ref RexClient) _work;
    private void delegate(RexError) _failed;
    private Scope!Sched* _scope; // this and the next belong to the loop's thread
    private bool _isCancelled;
    private ManualResetEvent _isDone;
    private Throwable _defect;

    private this(RexLoop loop, void delegate(ref RexClient) work, void delegate(RexError) failed)
        @safe pure nothrow @nogc
    {
        _loop = loop;
        _work = work;
        _failed = failed;
    }

    /// Asks the task to end and returns at once. Its operations fail as
    /// `cancelled`. Callable from any thread.
    void cancel() @system => _loop.send(Order(this, true));

    /// Waits until the task has ended, on another thread than the loop's.
    bool wait(Duration atMost = Duration.max) @system
        => _isDone.waitUntil(deadlineIn(atMost)) == WaitStatus.ok;

    private void run() @system
    {
        scope (exit)
        {
            _isDone.set();
            _loop.taskEnded();
        }
        if (_isCancelled)
            return;
        try
            inScope(_loop._sched, (ref sc) {
                _scope = &sc;
                scope (exit)
                    _scope = null;
                _work(*_loop._client);
            });
        // What a task breaks must not end the connections of the others.
        catch (Throwable t)
        {
            _defect = t;
            if (_failed !is null)
                _failed(RexError(RexErrorKind.config, text("a Rex task failed: ", t.msg)));
            else
                error(i"rex: a task failed: $(t.msg)");
        }
    }
}

private struct Order
{
    RexTask task;
    bool isCancellation;
}

/// The thread, its event loop and the client.
final class RexLoop
{
    private Sched _sched;
    private RexClient* _client;
    private Thread _thread;
    private Mutex _lock;
    private Order[] _orders;
    private uint _live; // tasks that have not ended
    private Condition _idle;
    private AutoResetEvent _ready;
    private ManualResetEvent _hasEnded; // the thread does nothing more
    private bool _isEnding, _isBroken;
    private RexError _why;

    /// Starts the thread, which runs until $(LREF finish) or the end of the program.
    this() @system
    {
        _thread = new Thread(&main);
        _thread.isDaemon = true;
        _thread.start();
    }

    /// The loop that the program's connections share. The first call makes it.
    static RexLoop common() @system
    {
        auto g = commonLock.guard();
        if (theCommon is null)
            theCommon = new RexLoop;
        return theCommon;
    }

    /**
    Runs `work` on the loop, in a scope of its own. Callable from any thread.

    `failed` learns, on the loop's thread, that the system gave no event loop or that
    `work` threw.
    */
    RexTask start(void delegate(ref RexClient) work, void delegate(RexError) failed = null) @system
    {
        auto task = new RexTask(this, work, failed);
        send(Order(task));
        return task;
    }

    /// Runs `work` on the loop, waits for its end and rethrows what it threw.
    void run(scope void delegate(ref RexClient) work) @system
    {
        RexError why;
        auto task = start(work, (RexError e) { why = e; });
        cast(void) task.wait();
        if (task._defect !is null)
            throw task._defect;
        if (why != RexError.init)
            throw new Exception(why.toString);
    }

    /// Waits until no task runs, on another thread than the loop's. False when some
    /// still do after `atMost`.
    bool waitIdle(Duration atMost) @system
    {
        const deadline = deadlineIn(atMost);
        auto g = _lock.guard();
        while (_live)
            if (!_idle.waitUntil(g, deadline))
                return false;
        return true;
    }

    /**
    Ends the common loop, if there is one: waits for its tasks, cancels those that
    still run after `atMost`, and ends the thread. False when some had to be
    cancelled. A later call of $(LREF common) makes a new loop.
    */
    static bool finish(Duration atMost) @system
    {
        RexLoop loop;
        {
            auto g = commonLock.guard();
            loop = theCommon;
            theCommon = null;
        }
        return loop is null || loop.end(atMost);
    }

    private bool end(Duration atMost) @system
    {
        const wasIdle = waitIdle(atMost);
        {
            auto g = _lock.guard();
            _isEnding = true;
        }
        _ready.set();
        if (_hasEnded.waitUntil(deadlineIn(1.seconds)) == WaitStatus.ok)
            _thread.join();
        return wasIdle;
    }

    private void send(Order order) @system
    {
        {
            auto g = _lock.guard();
            if (!_isBroken)
            {
                _orders ~= order;
                _live += !order.isCancellation;
                _ready.set();
                return;
            }
        }
        if (!order.isCancellation)
            refuse(order.task);
    }

    private void refuse(RexTask task) @system
    {
        if (task._failed !is null)
            task._failed(_why);
        task._isDone.set();
    }

    private void taskEnded() @system
    {
        auto g = _lock.guard();
        if (--_live == 0)
            cast(void) _idle.notifyAll();
    }

    private void main() @system
    {
        scope (exit)
        {
            destroy(_sched); // closes the descriptors of the loop
            _hasEnded.set();
        }
        // Stacks are made as the connections need them.
        auto made = Sched.create(_sched, SchedOptions(stackSize: 512 * 1024, maxFibers: 1024, prefill: 1));
        IoError why;
        if (made.hasError)
            why = made.error;
        else
        {
            auto ran = _sched.run(&serve);
            if (ran.hasError)
                why = ran.error;
        }
        Order[] orders;
        {
            auto g = _lock.guard();
            _isBroken = true;
            _why = RexError(RexErrorKind.unavailable, _isEnding ? "the Rex connections have ended"
                : text("there is no event loop: ", why.kind, " ", why.context));
            orders = _orders;
            _orders = null;
        }
        foreach (order; orders)
            if (!order.isCancellation)
            {
                refuse(order.task);
                taskEnded();
            }
    }

    private void serve() @system
    {
        auto served = withHttpClient!((ref client) {
            _client = &client;
            inScope(_sched, (ref sc) {
                for (;;)
                {
                    foreach (order; takeOrders())
                    {
                        auto task = order.task;
                        if (order.isCancellation)
                        {
                            task._isCancelled = true;
                            if (task._scope !is null)
                                task._scope.cancel();
                        }
                        else if (!sc.trySpawn(&task.run))
                        {
                            if (task._failed !is null)
                                task._failed(RexError(RexErrorKind.unavailable, "too many Rex connections"));
                            task._isDone.set();
                            taskEnded();
                        }
                    }
                    if (isEnding)
                    {
                        sc.cancel();
                        client.lifetime.cancel(); // what outlives a task, such as an SSH connection
                        break;
                    }
                    if (_ready.waitUntil(MonoTime.max, true) != WaitStatus.ok)
                        break;
                }
            });
        })(_sched);
        if (served.hasError)
            error(i"rex: the client could not start: $(served.error)");
    }

    private bool isEnding() @system
    {
        auto g = _lock.guard();
        return _isEnding;
    }

    private Order[] takeOrders() @system
    {
        auto g = _lock.guard();
        auto taken = _orders;
        _orders = null;
        return taken;
    }
}

private __gshared Mutex commonLock;
private __gshared RexLoop theCommon;

// The thread must not go on while the program is taken apart around it.
shared static ~this()
{
    cast(void) RexLoop.finish(Duration.zero);
}

/// Runs `work` in a scope, and rethrows what a fiber of it threw.
void inScope(ref Sched sched, scope void delegate(ref Scope!Sched) work) @system
{
    auto outcome = withScope!((ref sc) => work(sc))(sched);
    if (outcome.hasError && outcome.error.defect !is null)
        throw outcome.error.defect;
}

/// When `time` from now has passed; never for `Duration.max`.
package MonoTime deadlineIn(Duration time) @safe nothrow @nogc
    => time == Duration.max ? MonoTime.max : MonoTime.currTime + time;

@("rex.loop.tasksShareOneThreadAndEndAlone")
@system unittest
{
    import core.time : seconds;

    auto loop = RexLoop.common;
    Thread[2] threads;
    AutoResetEvent[2] met;
    bool wasCancelled, hasSurvived;
    auto first = loop.start((ref client) {
        threads[0] = Thread.getThis;
        met[1].set();
        AutoResetEvent never;
        wasCancelled = never.waitUntil(MonoTime.max, true) == WaitStatus.cancelled;
    });
    auto second = loop.start((ref client) {
        met[1].wait();
        threads[1] = Thread.getThis;
        met[0].set();
        cast(void) met[1].waitUntil(deadlineIn(10.seconds), true);
        hasSurvived = true;
    });
    met[0].wait();
    first.cancel();
    assert(first.wait(10.seconds) && wasCancelled);
    assert(!second.wait(Duration.zero), "the other task went on");
    met[1].set();
    assert(second.wait(10.seconds) && hasSurvived);
    assert(threads[0] is threads[1] && threads[0] !is Thread.getThis);
}

@("rex.loop.aDefectEndsOneTask")
@system unittest
{
    import core.time : seconds;

    string why;
    auto broken = RexLoop.common.start((ref client) => throw new Exception("broken"),
        (RexError e) { why = e.toString; });
    assert(broken.wait(10.seconds));
    assert(why == "a Rex task failed: broken", why);
    bool ran;
    RexLoop.common.run((ref client) { ran = true; });
    assert(ran);
}

@("rex.loop.finishCancelsWhatIsLeftAndEndsTheThread")
@serial @system unittest
{
    auto loop = RexLoop.common;
    bool wasCancelled;
    auto task = loop.start((ref client) {
        AutoResetEvent never;
        wasCancelled = never.waitUntil(MonoTime.max, true) == WaitStatus.cancelled;
    });
    assert(!RexLoop.finish(Duration.zero));
    assert(wasCancelled && task.wait(Duration.zero) && !loop._thread.isRunning);

    string why;
    assert(loop.start((ref client) {}, (RexError e) { why = e.toString; }).wait(Duration.zero));
    assert(why == "the Rex connections have ended", why);

    bool ran;
    assert(RexLoop.common !is loop);
    RexLoop.common.run((ref client) { ran = true; });
    assert(ran && RexLoop.finish(10.seconds) && RexLoop.finish(Duration.zero));
}
