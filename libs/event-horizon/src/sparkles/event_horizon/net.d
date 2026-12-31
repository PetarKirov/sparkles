/**
The network capability's vocabulary (SPEC §10.3, networking.md §3): the
options and results of a stream, the concepts that code generic over the
network requires, and `Receiver`, which lends received bytes.

$(B Effects-side module): no ring imports. The live network is
`RingNet`, its deterministic double `SimNet`.
*/
module sparkles.event_horizon.net;

import core.time : Duration;

public import sparkles.event_horizon.address;

import sparkles.event_horizon.capability : isCapability;
import sparkles.event_horizon.errors : IoResult, ioErr, ioOk;

/// Options of a connected stream (EHN8). One that the platform cannot honour
/// makes the creation fail with `unsupported`. A Unix-domain stream never waits
/// to fill a segment, so `noDelay` holds there whatever its value, and it has no
/// probes, so `keepAlive` is `unsupported`.
struct StreamOptions
{
    /// Sends at once instead of waiting to fill a segment (`TCP_NODELAY`). On
    /// by default: a request-response protocol writes a message and waits,
    /// which is the case Nagle's algorithm delays.
    bool noDelay = true;

    /// Idle time before the first probe of a silent peer, rounded up to whole
    /// seconds; zero is off. After it a probe is sent every 15 s, and the
    /// connection fails when four stay unanswered.
    Duration keepAlive;
}

/// Options of a listener (EHN8).
struct ListenOptions
{
    /// Connections that may wait for an `accept`.
    uint backlog = 1024;

    /// Binds while connections of an earlier listener linger. POSIX only:
    /// Windows allows that by default, and gives the option another meaning.
    bool reuseAddress = true;

    /// An IPv6 listener never accepts IPv4.
    bool v6Only = true;

    /// Several listeners share the port (`SO_REUSEPORT`).
    bool sharePort = false;

    /// Applied to every accepted stream.
    StreamOptions accepted;
}

/// How far a gathering send came (EHN10).
struct SendResult
{
    /// Bytes the system accepted, exact after a failure or a cancellation too.
    size_t accepted;

    /// Success only when every byte was accepted.
    IoResult!void status = ioOk();

    /// Whether the send ended early.
    bool hasError() const @safe pure nothrow @nogc => status.hasError;
}

/// The most segments one `sendAll` takes.
enum size_t maxSendSegments = 16;

// ── the concepts (EHN42; exact-expression traits, `isClock`-style) ──────────

/// An ordered, reliable stream of bytes in both directions, owned by its handle.
enum bool isByteStream(S) = !__traits(isCopyable, S)
    && __traits(compiles, (ref S s, scope ubyte[] memory, scope const(ubyte)[][] segments) {
        IoResult!uint n = s.recvInto(memory); // zero exactly at the peer's end
        SendResult r = s.sendAll(segments);
        IoResult!void d = s.shutdownSend();
        IoResult!SockAddr l = s.localAddress();
        IoResult!SockAddr p = s.peerAddress();
        s.close();
    });

/// Something that yields connected streams.
enum bool isListener(L) = !__traits(isCopyable, L)
    && __traits(compiles, (ref L l) {
        static assert(isByteStream!(typeof(l.accept().value)));
        IoResult!SockAddr at = l.localAddress();
        l.close();
    });

/// The network capability: connects and listens.
enum bool isNet(C) = isCapability!C && C.capName == "net"
    && isByteStream!(C.Stream) && isListener!(C.Listener)
    && __traits(compiles, (ref C c) {
        IoResult!(C.Stream) s = c.connect(SockAddr.init, StreamOptions.init);
        IoResult!(C.Listener) l = c.listen(SockAddr.init, ListenOptions.init);
    });

// ── lent receiving (EHN15) ──────────────────────────────────────────────────

/**
Receives from a stream and lends the bytes, instead of filling memory that the
caller provides. The stream must outlive the receiver and stay where it is.

The slice that `next` returns is valid until the next call of `next`, `release`
or `into`, or until the receiver ends. In a debug build its memory is then
overwritten, so that a use after its end shows.
*/
struct Receiver(S)
if (isByteStream!S)
{
    import sparkles.base.buffer : HeapBuffer;

    @disable this(this);

    /// The byte a debug build leaves in memory whose loan has ended.
    enum ubyte poison = 0xDB;

    /// Receives from `stream` into memory of its own, `capacity` bytes.
    this(return ref S stream, size_t capacity) @trusted
    in (capacity > 0)
    {
        _stream = &stream;
        _memory.length = capacity;
    }

    ~this()
    {
        release();
    }

    /// Parks until bytes arrive and lends them; empty at the peer's end.
    IoResult!(const(ubyte)[]) next() return
    {
        release();
        auto got = _stream.recvInto(_memory[]);
        if (got.hasError)
            return ioErr!(const(ubyte)[])(got.error);
        _lent = got.value;
        if (_lent > 0)
            note(1);
        const(ubyte)[] slice = _memory[][0 .. _lent];
        return ioOk(slice);
    }

    /// Ends the loan of the last slice early.
    void release()
    {
        if (_lent == 0)
            return;
        debug _memory[][0 .. _lent] = poison;
        _lent = 0;
        note(-1);
    }

    /// Receives into the caller's memory instead.
    IoResult!uint into(scope ubyte[] memory)
    {
        release();
        return _stream.recvInto(memory);
    }

    /// Bytes this receiver holds while `next` waits.
    size_t idleBytes() const => _memory.length;

private:
    /// A simulated stream counts loans, so that a test can find a leaked one.
    void note(int change)
    {
        static if (__traits(compiles, _stream.noteLoan(change)))
            _stream.noteLoan(change);
    }

    S* _stream;
    HeapBuffer!ubyte _memory;
    size_t _lent;
}
