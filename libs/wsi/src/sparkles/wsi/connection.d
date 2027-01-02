/**
Values that name one open window-system connection, and show that its owner
lends it now.

A renderer's driver may use the connection itself: Mesa's Wayland code reads
the shared display while it acquires, presents and queries. Where the window
system needs that prepared (`requiresBorrow`), the program borrows the
connection (`beginNativeIo`), hands the $(LREF NativeConnection) to the calls
that need it, and ends the borrow (`endNativeIo`). Elsewhere nothing is lent,
and the backend's `connection` gives out the same kind of value as a mere name.

A value is only ever made by a backend. It may be copied and kept: every copy
stops being `ready` the moment the borrow ends or the backend closes, and none
of them is ever ready again.
*/
module sparkles.wsi.connection;

import core.atomic : atomicOp;
import core.memory : pureMalloc;

import sparkles.wsi.types : BackendKind;

/**
Which connection a window or a $(LREF NativeConnection) belongs to. Ids are
never reused, unlike the native handles: a later display can get a closed
one's address.

On Wayland and X11 each open backend is a connection of its own, and a thread
can own several. On Win32, AppKit and Android the connection is the thread that
owns the windows.
*/
struct ConnectionId
{
    BackendKind backend; ///
    private ulong serial;

@safe pure nothrow @nogc:

    /// Whether a backend gave this id out; `ConnectionId.init` names nothing.
    bool valid() const => serial != 0;
}

/**
Whether calls that may use `backend`'s connection need it lent to them first,
by `beginNativeIo`: on Wayland, because the event loop's pending read of the
display has to end before a driver reads it, and on AppKit, where nothing is
prepared and the borrow shows that the main thread lends the layer. X11, Win32
and Android lend nothing.
*/
bool requiresBorrow(BackendKind backend) @safe pure nothrow @nogc
    => backend == BackendKind.wayland || backend == BackendKind.appkit;

/// ditto
@("wsi.connection.requiresBorrow")
@safe pure nothrow @nogc unittest
{
    assert(requiresBorrow(BackendKind.wayland) && requiresBorrow(BackendKind.appkit));
    assert(!requiresBorrow(BackendKind.x11) && !requiresBorrow(BackendKind.win32)
        && !requiresBorrow(BackendKind.android));
}

/**
One connection, named by its backend: the borrow `beginNativeIo` hands out, or
the token a backend that lends nothing gives out as `connection`.

`NativeConnection.init` names nothing and is never ready.
*/
struct NativeConnection
{
    private const(Lease)* lease;
    private ulong serial;
    private ConnectionId id_;

    // A constructor that only this module calls: it also takes away the
    // struct literal, so no other module can make a value that is ready.
    private this(const(Lease)* lease, ulong serial, ConnectionId id) @safe pure nothrow @nogc
    {
        this.lease = lease;
        this.serial = serial;
        this.id_ = id;
    }

@safe nothrow @nogc const:

    /**
    Whether the connection may be used now, by this thread: the borrow has not
    ended, the backend is open, and the caller is its owner thread. Waits for
    nothing and calls nothing; safe to ask at any time, from any thread, also
    after the backend is gone.
    */
    bool ready()
        // The thread first: only the owner writes `current`.
        => lease !is null && lease.thread == threadSerial && lease.current == serial;

    /// Whether this is `ready` and names the connection `other` does: a
    /// window's is `NativeHandles.connection`.
    bool readyFor(ConnectionId other) => id_ == other && ready;

    /// The connection named, which stays the answer once it is not ready.
    ConnectionId id() pure => id_;
}

// Where a connection's current borrow is kept, apart from the backend, so that
// a value can be asked after the backend is gone. Never freed: a thread's
// leases are linked for its later connections to use again. Serials are never
// reused, so an old value cannot match a lease's next borrow.
private struct Lease
{
    Lease* next;
    ulong thread;  // the owner's `threadSerial`; never changes
    ulong current; // the borrow that is out; 0 for none
    bool taken;    // by an open backend
}

private Lease* leases; // this thread's

private shared ulong lastSerial;

private ulong nextSerial() @trusted nothrow @nogc => atomicOp!"+="(lastSerial, 1);

// This thread's own number, which no later thread gets.
private ulong threadSerial() @safe nothrow @nogc
{
    static ulong mine;
    if (mine == 0)
        mine = nextSerial();
    return mine;
}

/**
A backend's side of its $(LREF NativeConnection)s: what it lends, whether it
is lent, and that it is no more. Used on the owner thread alone.
*/
package(sparkles.wsi) struct ConnectionLender
{
    private Lease* lease;
    private ConnectionId id_;
    private bool open_;

    @disable this(this);

package(sparkles.wsi) @safe nothrow @nogc:

    /// The backend opens, on the thread that will own it.
    void open(BackendKind backend)
    {
        const perThread = backend != BackendKind.wayland && backend != BackendKind.x11;
        id_ = ConnectionId(backend, perThread ? threadSerial : nextSerial);
        open_ = true;
    }

    /// Whether there is a connection to lend. False from the start of the
    /// backend's close, which may still run callbacks of the program's.
    bool isOpen() const pure => open_;

    ConnectionId id() const pure => id_;

    /// Whether a value is out that is still ready.
    bool lent() const pure => lease !is null && lease.current != 0;

    /// Whether `borrow` is that value.
    bool lentAs(in NativeConnection borrow) const pure
        => lent && borrow.lease is lease && borrow.serial == lease.current;

    /// Lends the connection: the one value ready from now on. Not ready when
    /// the lender is not open, or without memory for the first lease.
    NativeConnection lend()
    {
        if (!open_)
            return NativeConnection.init;
        if (lease is null)
            lease = takeLease();
        if (lease is null)
            return NativeConnection.init;
        lease.current = nextSerial;
        return NativeConnection(lease, lease.current, id_);
    }

    /// The value of a backend that lends nothing: the same one until it closes.
    NativeConnection token()
        => lent ? NativeConnection(lease, lease.current, id_) : lend();

    /// Ends what is lent: no copy of it is ready any more.
    void end() pure
    {
        if (lease !is null)
            lease.current = 0;
    }

    /// The backend closes: nothing is lent from now on.
    void close() pure
    {
        open_ = false;
        end();
        if (lease !is null)
            lease.taken = false;
        lease = null;
    }

    private static Lease* takeLease() @trusted
    {
        for (auto l = leases; l !is null; l = l.next)
            if (!l.taken)
            {
                l.taken = true;
                return l;
            }
        auto made = cast(Lease*) pureMalloc(Lease.sizeof);
        if (made is null)
            return null;
        *made = Lease(next: leases, thread: threadSerial, taken: true);
        return leases = made;
    }
}

@("wsi.connection.aValueIsReadyOnlyWhileItIsLent")
@safe nothrow @nogc unittest
{
    ConnectionLender wayland;
    wayland.open(BackendKind.wayland);
    assert(!NativeConnection.init.ready && !NativeConnection.init.id.valid);
    assert(!wayland.lent);

    const first = wayland.lend();
    const copy = first;
    assert(first.ready && copy.ready && wayland.lent && wayland.lentAs(copy));
    assert(first.readyFor(wayland.id) && first.id.backend == BackendKind.wayland);

    // Its end reaches every copy, and the next borrow revives none.
    wayland.end();
    assert(!first.ready && !copy.ready && !wayland.lent);
    const second = wayland.lend();
    assert(second.ready && !first.ready && !wayland.lentAs(first));
    assert(second.id == first.id, "the connection is the same one");

    // Another connection of the same thread, and one that takes over the
    // lease of a closed one: neither is the first.
    ConnectionLender other;
    other.open(BackendKind.wayland);
    assert(other.id != wayland.id);
    assert(!second.readyFor(other.id) && !other.lentAs(second));
    wayland.close();
    assert(!second.ready && second.id.valid);
    const reused = other.lend();
    assert(reused.ready && !second.ready && !first.ready);
    other.close();
}

@("wsi.connection.aTokenIsTheSameUntilTheBackendCloses")
@safe nothrow @nogc unittest
{
    ConnectionLender x11, second;
    x11.open(BackendKind.x11);
    second.open(BackendKind.x11);
    const a = x11.token, b = x11.token, c = second.token;
    assert(a == b && a.ready && c.ready);
    assert(a.id != c.id, "a thread can own several X11 connections");
    x11.close();
    assert(!a.ready && !b.ready && c.ready);
    second.close();

    // A close ends it for good: asked again, there is nothing to name.
    assert(!x11.isOpen && !x11.token.ready && !x11.lend.ready && !x11.lent);

    // Win32's windows belong to the thread, whichever backend made them.
    ConnectionLender one, two;
    one.open(BackendKind.win32);
    two.open(BackendKind.win32);
    assert(one.id == two.id && one.id != a.id);
    one.close();
    two.close();
}

@("wsi.connection.onlyTheOwnerThreadFindsItReady")
@system unittest
{
    import core.thread : Thread;

    ConnectionLender wayland, win32;
    wayland.open(BackendKind.wayland);
    win32.open(BackendKind.win32);
    const borrow = wayland.lend();
    const here = win32.token;
    bool ready = true;
    ConnectionId there;
    auto other = new Thread({
        ready = borrow.ready || here.ready;
        ConnectionLender theirs;
        theirs.open(BackendKind.win32);
        there = theirs.id;
        theirs.close();
    });
    other.start();
    other.join();
    assert(!ready && borrow.ready && here.ready);
    assert(there.valid && there != here.id, "another thread's windows are another connection");
    wayland.close();
    win32.close();
}
