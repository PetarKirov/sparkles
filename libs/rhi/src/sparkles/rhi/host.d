/**
Host-side helpers: memory outside the garbage collector, a pin that lasts a
call, and the count of calls that are using an object.
*/
module sparkles.rhi.host;

import core.lifetime : emplace;
import core.stdc.stdlib : calloc, free;
import core.time : MonoTime;

import sparkles.base.sync.address_wait : waitWhile, wakeAll;
import sparkles.base.sync.parker : pin, unpin;
import sparkles.base.sync.platform : NativePlatform, Order;
import sparkles.rhi.types : nativeTimeout;

package(sparkles.rhi) nothrow @nogc
{

/// How often this thread asked the C heap for memory (RHG8).
version (RhiTestHooks) uint allocations;

/// What this thread took from it and has not given back.
version (RhiTestHooks) ptrdiff_t held;

private void count(ptrdiff_t change) @safe
{
    version (RhiTestHooks)
        held += change;
}

/// Which of this thread's next requests finds the host out of memory, counted
/// from one; zero for none.
version (RhiTestHooks) uint failsAt;

/// Counts a request; whether a test wants it to fail.
private bool refused() @safe
{
    version (RhiTestHooks)
    {
        ++allocations;
        return failsAt != 0 && --failsAt == 0;
    }
    else
        return false;
}

/// A `T` in its initial state, or null when the host is out of memory.
T* make(T)() @system
{
    auto p = refused ? null : cast(T*) calloc(1, T.sizeof);
    if (p is null)
        return null;
    count(1);
    return emplace(p);
}

/// Releases what `make` returned; null is ignored.
void unmake(T)(ref T* p) @system
{
    if (p !is null)
    {
        static if (is(typeof(p.__xdtor)))
            p.__xdtor();
        count(-1);
        free(p);
        p = null;
    }
}

/// `length` initial `T`s, or null when the host is out of memory. An empty
/// array needs no memory, so `ok` and not the slice says whether it worked.
T[] makeArray(T)(size_t length, out bool ok) @system
{
    ok = true;
    if (length == 0)
        return null;
    auto p = refused ? null : cast(T*) calloc(length, T.sizeof);
    if (p is null)
    {
        ok = false;
        return null;
    }
    count(1);
    auto result = p[0 .. length];
    foreach (ref item; result)
        emplace(&item);
    return result;
}

/// Releases what `makeArray` returned.
void unmakeArray(T)(ref T[] array) @system
{
    if (array.ptr !is null)
        count(-1);
    free(array.ptr);
    array = null;
}

/// Nanoseconds from `start` to now.
ulong nanosecondsSince(MonoTime start) @safe => nativeTimeout(MonoTime.currTime - start);

/// Whether this thread runs a diagnostic callback, which must not call the
/// library (RHG2).
debug private bool inCallback;

/// Asserts that no diagnostic callback is calling the library.
pragma(inline, true) void notInCallback() @safe
{
    debug assert(!inCallback, "a diagnostic callback called the library (RHG2)");
}

/// Runs `callback`, which must not come back.
void callBack(scope void delegate() nothrow @nogc callback)
{
    notInCallback;
    debug
    {
        inCallback = true;
        try
            callback();
        catch (Error e) // ends it too; a `scope (exit)` does not run for one here
        {
            inCallback = false;
            throw e;
        }
        inCallback = false;
    }
    else
        callback();
}

/// Pins its thread's fiber until destroyed (RHG3): a wait inside blocks the
/// thread, and no other fiber of it enters the library meanwhile.
struct Pinned
{
@trusted nothrow @nogc:
    private bool held;

    @disable this(this);

    /// Pins.
    static Pinned enter()
    {
        notInCallback;
        pin!()();
        Pinned p;
        p.held = true;
        return p;
    }

    ~this()
    {
        if (held)
            unpin!()();
    }
}

/**
How many calls are inside an object (RHQ16). The object's destruction closes
it, which waits for them: on a live device there are none, and on a lost one
each returns promptly. A call gets in through $(LREF countIn) alone.
*/
struct Uses
{
@trusted nothrow @nogc:
    /// Twice the calls inside, plus one while a destruction waits.
    private shared uint word;

    /// A call enters.
    private void enter() => cast(void) NativePlatform.fetchAdd!(Order.acqRel)(word, 2u);

    /// It leaves, and touches the object no more.
    private void leave()
    {
        // The object may be gone once the count falls, so the wake uses its
        // address only as a key.
        if (NativePlatform.fetchAdd!(Order.acqRel)(word, cast(uint) -2) == 3)
            wakeAll(word);
    }

    /// Waits until no call is inside. The caller is pinned.
    void drain()
    {
        uint seen = NativePlatform.fetchOr!(Order.acqRel)(word, 1u) | 1;
        while (seen != 1)
        {
            waitWhile(word, seen);
            seen = NativePlatform.load!(Order.acquire)(word);
        }
    }

    /// How many calls are inside.
    uint count() => NativePlatform.load!(Order.acquire)(word) / 2;
}

/// A call inside the objects it names, until destroyed.
struct Inside(Names)
{
@system nothrow @nogc:
    private Names names;
    bool lost; /// What the loss mark read once the call was counted.

    @disable this(this);

    ~this()
    {
        names.each((ref Uses uses) => uses.leave());
    }
}

/**
Counts a call into every object `names.each` visits, and only then asks
`isLost`. The order is what RHQ16 rests on: a destruction on a lost device
either finds the count and waits for the call, or came first, and then the call
finds the loss. Asked the other way around, a call that found the device live
could meet a destruction before it was counted, and go on with freed memory.

The count protects nothing from a handle that was destroyed before the call
began: the call then writes its count into freed memory. Such a call was never
admitted before the destruction, which RHQ16 leaves to the program.
*/
Inside!Names countIn(Names)(Names names, scope bool delegate() nothrow @nogc isLost) @system
{
    notInCallback;
    names.each((ref Uses uses) => uses.enter());
    return Inside!Names(names, isLost());
}

}

/// A callback that ends in an `Error` has ended: the test that catches it goes on
/// with the library (RHG2).
@("rhi.host.callBack.error")
@system unittest
{
    import core.exception : AssertError;

    bool thrown;
    try
        callBack(() { assert(thrown, "a callback's own"); });
    catch (AssertError)
        thrown = true;
    assert(thrown);
    notInCallback;
    callBack(() {});
}

/// A destruction outlasts every call that entered before it.
@("rhi.host.Uses.drain")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;

    Uses uses;
    uses.drain(); // nothing inside: returns at once
    uses = Uses.init;

    shared bool left;
    uses.enter();
    auto caller = new Thread({
        foreach (_; 0 .. 1000)
            Thread.yield();
        atomicStore(left, true);
        uses.leave();
    }).start();
    uses.drain();
    assert(atomicLoad(left) && uses.count == 0);
    caller.join();
}
