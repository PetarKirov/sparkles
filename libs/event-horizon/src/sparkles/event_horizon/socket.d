/**
Sockets that own their descriptor, and the live network capability
(networking.md §3).

A `Stream`, a `Listener` and a `DgramSocket` are move-only: exactly one value
owns a descriptor, and it closes when that value ends. Every operation that
waits parks the calling fiber until the operation has ended, so memory lent to
it is free when it returns, whatever the outcome.
*/
module sparkles.event_horizon.socket;

version (Posix) version = EhSocket;
version (Windows) version = EhSocket;
version (EhSocket)  :

import core.lifetime : move;
import core.stdc.errno : EAGAIN, ECANCELED, ECONNABORTED, ECONNRESET, EINTR, EIO, ENOTCONN;

import sparkles.event_horizon.address : AddressFamily, SockAddr;
import sparkles.event_horizon.buffer : Buf;
import sparkles.event_horizon.cause : interruptRequested;
import sparkles.event_horizon.errors : IoResult, OpKind, fromRes, ioErr, ioOk;
import sparkles.event_horizon.net : ListenOptions, SendResult, StreamOptions,
    maxSendSegments;
import sparkles.event_horizon.op : IoSegment, KernelTimespec, OpAccept, OpConnect, OpRecv,
    OpRecvSelect, OpSend, OpSendSegments, OpTimeout, ioSegment;
import sparkles.event_horizon.sched : AwaitOutcome, Sched;
import sparkles.event_horizon.socket_calls;
import sparkles.event_horizon.sys.descriptor : BorrowedFd, NativeHandle;

/**
The one owner of a socket's descriptor. It knows which operations run on the
socket, because ending the socket under a parked fiber is a programmer error
(EHN5): the system could give the descriptor's number to another socket, and the
operation would act on that one. So is a second operation in the same direction: a
backend built on readiness has one waiter per socket and direction, and the first
fiber would never wake.
*/
private struct SocketOwner
{
    private int _fd = -1;
    /// Whether an operation waits for the peer, and whether one sends to it.
    private bool _receiving, _sending;

    @disable this(this);

    this(int fd) @safe nothrow @nogc
    {
        _fd = fd;
    }

    ~this() @safe nothrow @nogc
    {
        close();
    }

    /// Called by `core.lifetime.move` on the new value.
    void opPostMove(ref const SocketOwner) const @safe pure nothrow @nogc
    {
        assert(!running, "a socket was moved while an operation runs on it");
    }

    void close() @safe nothrow @nogc
    {
        assert(!running, "a socket was closed while an operation runs on it");
        if (_fd < 0)
            return;
        closeSocket(_fd);
        _fd = -1;
    }

    private bool running() const @safe pure nothrow @nogc => _receiving || _sending;

    /// Runs one operation of the calling fiber to its end.
    AwaitOutcome await(Op)(Op op)
    {
        enum receives = is(Op == OpAccept) || is(Op == OpRecv) || is(Op == OpRecvSelect);
        static assert(receives || is(Op == OpConnect) || is(Op == OpSend) || is(Op == OpSendSegments),
            "say which direction this operation uses");

        auto task = Sched.tryCurrent();
        assert(task !is null, "socket operations must run on a scheduler fiber");
        static if (is(Op == OpAccept))
            assert(!_receiving, "two fibers accept from one listener");
        else static if (receives)
            assert(!_receiving, "two fibers receive from one stream");
        else
            assert(!_sending, "two fibers send on one stream");
        auto busy = receives ? &_receiving : &_sending;
        *busy = true;
        scope (exit)
        {
            assert(*busy, "a socket was moved while an operation ran on it");
            *busy = false;
        }
        return task.owner.await(move(op));
    }
}

/// What the three handles have in common.
private mixin template OwnedSocket()
{
    private SocketOwner _socket;

    /// Takes ownership of `fd`, a socket of the kind this type names. One that
    /// the system made non-blocking or blocking against the needs of the loop's
    /// backend must be corrected first; `RingNet` creates sockets as needed.
    this(int fd) @safe nothrow @nogc
    {
        _socket = SocketOwner(fd);
    }

    /// Whether this owns a descriptor.
    bool valid() const @safe pure nothrow @nogc => _socket._fd >= 0;

    /// The descriptor, which stays this value's own; -1 for none.
    int fd() const @safe pure nothrow @nogc => _socket._fd;

    /// Lends the descriptor.
    BorrowedFd borrowFd() const @safe pure nothrow @nogc
    {
        version (Windows)
            return BorrowedFd((() @trusted => cast(NativeHandle) cast(size_t) fd)());
        else
            return BorrowedFd(fd);
    }

    /// Closes now; a second call does nothing. No fiber may have an operation
    /// running on the socket.
    void close() @safe nothrow @nogc
    {
        _socket.close();
    }

    /// The address the socket is bound to, with the port the system chose.
    IoResult!SockAddr localAddress() const @safe nothrow @nogc => localAddressOf(fd);

    package AwaitOutcome await(Op)(Op op) => _socket.await(move(op));
}

/// A connected stream: TCP, or Unix-domain.
struct Stream
{
    mixin OwnedSocket;

    /// The most bytes one operation takes: every system transfers this much,
    /// and the count fits a completion.
    private enum size_t maxTransfer = 1 << 30;

    private static bool isInterrupted() @safe nothrow @nogc
    {
        auto task = Sched.tryCurrent();
        return task !is null && interruptRequested(task.ectx);
    }

    /// Parks until bytes arrive in `memory`, and returns how many. Zero means
    /// that the peer has ended its direction in order, and nothing else does. What
    /// had arrived when the fiber was cancelled is still returned (EHN12).
    IoResult!uint recvInto(scope ubyte[] memory) @safe nothrow @nogc
    in (memory.length > 0, "zero bytes received would mean the end of the stream")
    {
        if (memory.length > maxTransfer)
            memory = memory[0 .. maxTransfer];
        // The fiber stays parked until the system is done with the memory.
        auto window = (() @trusted => Buf.fromForeign(memory, null))();
        const runs = !isInterrupted;
        int res = await(OpRecv(fd, move(window))).res;
        // Windows completes such an operation with its bytes. The other systems let
        // the cancellation win until the completion has been taken.
        version (Posix)
            if (res == -ECANCELED && runs)
            {
                const got = receiveNow(fd, memory);
                if (got != -EAGAIN)
                    res = got;
            }
        return fromRes(res, OpKind.recv);
    }

    /**
    Sends the segments in order as if they were one, and returns when the system
    has accepted every byte or the stream has failed. `SendResult.accepted` is
    exact after a failure and a cancellation too.
    */
    SendResult sendAll(scope const(ubyte)[][] segments...) @safe nothrow @nogc
    in (segments.length <= maxSendSegments)
    {
        SendResult result;
        size_t done; // bytes of the first segment that are accepted
        for (;;)
        {
            while (segments.length > 0 && done >= segments[0].length)
            {
                done -= segments[0].length;
                segments = segments[1 .. $];
            }
            if (segments.length == 0)
                return result;

            IoSegment[maxSendSegments] batch;
            uint count;
            size_t total;
            foreach (i, segment; segments)
            {
                auto bytes = segment[i == 0 ? done : 0 .. $];
                if (bytes.length > maxTransfer - total)
                    bytes = bytes[0 .. maxTransfer - total];
                if (bytes.length == 0)
                    continue;
                batch[count++] = ioSegment(bytes);
                total += bytes.length;
            }
            // As in `recvInto`: `batch` and the bytes outlive the operation.
            const res = await(OpSendSegments(fd, (() @trusted => batch.ptr)(), count)).res;
            if (res <= 0)
            {
                result.status = ioErr!void(res == 0 ? EIO : -res, OpKind.send);
                return result;
            }
            result.accepted += res;
            done += res;
        }
    }

    /// Ends the sending direction after the accepted bytes; receiving goes on.
    /// It does not wait for the peer and is no cancellation point.
    IoResult!void shutdownSend() @safe nothrow @nogc => endSending(fd);

    /// The peer's address.
    IoResult!SockAddr peerAddress() const @safe nothrow @nogc => peerAddressOf(fd);
}

/**
A socket that connections arrive at: TCP, or Unix-domain.

One that `RingNet` bound to a path removes the file of that path when it closes,
unless another socket has taken the path since.
*/
struct Listener
{
    mixin OwnedSocket;

    static if (!acceptedInherits)
    {
        private StreamOptions _accepted;
        private AddressFamily _family;
    }
    version (Posix)
        private BoundPath _path;

    ~this() @safe nothrow @nogc
    {
        close();
    }

    /// Closes now; a second call does nothing. No fiber may be accepting.
    void close() @safe nothrow @nogc
    {
        // The path goes first: a client then finds no socket, not a dead one.
        version (Posix)
            _path.remove(fd);
        _socket.close();
    }

    /// Parks until a connection arrives. One that its peer ended before it could
    /// be accepted is skipped: it is no fault of the listener.
    IoResult!Stream accept() @safe nothrow @nogc
    {
        for (;;)
        {
            const res = await(OpAccept(fd)).res;
            if (res == -ECONNABORTED || res == -ECONNRESET || res == -ENOTCONN)
                continue;
            if (res < 0)
                return ioErr!Stream(-res, OpKind.accept);
            auto stream = Stream(res);
            static if (!acceptedInherits)
                if (!setAcceptedOptions(res, _family, _accepted))
                    continue;
            return ioOk(move(stream));
        }
    }
}

/// An unconnected datagram socket.
struct DgramSocket
{
    mixin OwnedSocket;
}

/// The live network capability: TCP over IPv4 and IPv6, and Unix-domain streams
/// on POSIX systems, through the loop.
struct RingNet
{
    enum string capName = "net";

    /// The connected-stream handle type (SPEC §10.3 `isNet`).
    alias Stream = .Stream;

    /// The listening-socket handle type.
    alias Listener = .Listener;

    private Sched* _sched;

    /// Binds to the scheduler whose loop runs the operations.
    this(Sched* sched) @safe pure nothrow @nogc
    {
        _sched = sched;
    }

    /// Creates a listener at `at`; port 0 lets the system choose one, which
    /// `localAddress` tells. A path that exists fails with `addressInUse`, also
    /// when nothing listens there any more: only the program knows whether the
    /// file is its own.
    IoResult!Listener listen(SockAddr at, ListenOptions options = ListenOptions.init)
        @safe nothrow @nogc
    {
        auto made = openListener(at, options);
        if (made.hasError)
            return ioErr!Listener(made.error);
        auto listener = Listener(made.value);
        static if (!acceptedInherits)
        {
            listener._accepted = options.accepted;
            listener._family = at.family;
        }
        version (Posix)
            if (at.family == AddressFamily.unix)
                listener._path = BoundPath.of(at);
        return ioOk(move(listener));
    }

    /// Connects to `to`, parking until the peer has answered.
    IoResult!Stream connect(SockAddr to, StreamOptions options = StreamOptions.init)
        @safe nothrow @nogc
    {
        assert(Sched.tryCurrent() !is null && Sched.tryCurrent().owner is _sched,
            "connect must run on a fiber of the capability's scheduler");
        auto made = openStream(to.family, options);
        if (made.hasError)
            return ioErr!Stream(made.error);
        auto stream = Stream(made.value);
        int res = stream.await(OpConnect(stream.fd, to)).res;
        // The queue of the listener is full. Where the backend makes the call
        // itself, Linux says so at once and offers nothing to wait for; io_uring
        // waits, and gives up when a signal reaches the thread that does.
        while ((res == -EAGAIN || res == -EINTR) && to.family == AddressFamily.unix)
        {
            const slept = _sched.await(OpTimeout(KernelTimespec(0, 1_000_000))).res;
            if (slept < 0)
                return ioErr!Stream(-slept, OpKind.connect);
            res = stream.await(OpConnect(stream.fd, to)).res;
        }
        if (res < 0)
            return ioErr!Stream(-res, OpKind.connect);
        return ioOk(move(stream));
    }
}

static assert({
    import sparkles.event_horizon.net : isNet;

    return isNet!RingNet;
}());
