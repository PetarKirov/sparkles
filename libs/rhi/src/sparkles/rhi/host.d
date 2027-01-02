/**
Host-side helpers: memory outside the garbage collector, a pin that lasts a
call, and the count of calls that are using an object.
*/
module sparkles.rhi.host;

import core.lifetime : emplace;
import core.stdc.stdlib : calloc, free;

import sparkles.base.sync.address_wait : waitWhile, wakeAll;
import sparkles.base.sync.parker : pin, unpin;
import sparkles.base.sync.platform : NativePlatform, Order;

package(sparkles.rhi) nothrow @nogc
{

/// A `T` in its initial state, or null when the host is out of memory.
T* make(T)() @system
{
    auto p = cast(T*) calloc(1, T.sizeof);
    return p is null ? null : emplace(p);
}

/// Releases what `make` returned; null is ignored.
void unmake(T)(ref T* p) @system
{
    if (p !is null)
    {
        static if (is(typeof(p.__xdtor)))
            p.__xdtor();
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
    auto p = cast(T*) calloc(length, T.sizeof);
    if (p is null)
    {
        ok = false;
        return null;
    }
    auto result = p[0 .. length];
    foreach (ref item; result)
        emplace(&item);
    return result;
}

/// Releases what `makeArray` returned.
void unmakeArray(T)(ref T[] array) @system
{
    free(array.ptr);
    array = null;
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
each returns promptly.
*/
struct Uses
{
@trusted nothrow @nogc:
    /// Twice the calls inside, plus one while a destruction waits.
    private shared uint word;

    /// A call enters.
    void enter() => cast(void) NativePlatform.fetchAdd!(Order.acqRel)(word, 2u);

    /// It leaves, and touches the object no more.
    void leave()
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
