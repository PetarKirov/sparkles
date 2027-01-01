/**
The byte-stream abstraction under the Rex WebSocket client. A transport is
anything with blocking `read` and `write`: the event-horizon stream, the
Android framework stream, or an in-memory stream for tests.
*/
module sparkles.rex.stream;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;

/// The polling interval a worker's blocking stream uses so commands and
/// events keep moving while no traffic arrives.
enum int rexPollIntervalMs = 100;

/// A bidirectional byte stream. `read` returns 0 at end of stream.
abstract class RexStream
{
    /// Reads up to `buf.length` bytes; 0 means the peer closed its side.
    abstract RexResult!ptrdiff_t read(scope ubyte[] buf);

    /// Writes all of `data`, or fails.
    abstract RexResult!void write(scope const(ubyte)[] data);

    /// Releases the underlying handle. A TLS stream sends close_notify.
    abstract void close() nothrow;

    /// Drops a failed connection without waiting for a peer.
    void abort() nothrow => close();

    /// Changes the blocking receive/send timeout; 0 blocks forever.
    void setTimeout(int ms) nothrow {}

    /// Writes every byte of `data`.
    RexResult!void writeAll(scope const(ubyte)[] data)
    {
        return write(data);
    }

    /// Reads exactly `buf.length` bytes, or fails with `closed` on EOF.
    RexResult!void readExact(scope ubyte[] buf)
    {
        size_t done;
        while (done < buf.length)
        {
            auto r = read(buf[done .. $]);
            if (r.hasError)
                return rexFail!void(r.error.kind, r.error.message);
            if (r.value == 0)
                return rexFail!void(RexErrorKind.closed, "the peer closed the connection");
            done += cast(size_t) r.value;
        }
        return RexResult!void();
    }
}

/// An in-memory stream: bytes to read are supplied up front, writes are
/// collected. Used by the framing tests and by a mock server in one process.
class MemoryStream : RexStream
{
    private ubyte[] input;
    private size_t inPos;
    private ubyte[] output;
    private bool closed;

    /// Supplies bytes the next reads return.
    void pushInput(scope const(ubyte)[] bytes)
    {
        input ~= bytes;
    }

    /// The bytes written so far.
    const(ubyte)[] written() const
        => output;

    /// Takes and clears the written bytes.
    ubyte[] takeWritten()
    {
        auto out_ = output;
        output = null;
        return out_;
    }

    /// Whether `close` was called.
    bool isClosed() const
        => closed;

    /// How many input bytes remain unread.
    size_t remaining() const
        => input.length - inPos;

    override RexResult!ptrdiff_t read(scope ubyte[] buf)
    {
        if (closed)
            return rexFail!ptrdiff_t(RexErrorKind.closed, "stream is closed");
        const avail = input.length - inPos;
        if (avail == 0)
            return RexResult!ptrdiff_t(0);
        const n = buf.length < avail ? buf.length : avail;
        buf[0 .. n] = input[inPos .. inPos + n];
        inPos += n;
        return RexResult!ptrdiff_t(cast(ptrdiff_t) n);
    }

    override RexResult!void write(scope const(ubyte)[] data)
    {
        if (closed)
            return rexFail!void(RexErrorKind.closed, "stream is closed");
        output ~= data;
        return RexResult!void();
    }

    override void close() nothrow
    {
        closed = true;
    }
}

@("rex.stream.memoryReadsAndCollects")
@system unittest
{
    auto s = new MemoryStream;
    s.pushInput(cast(const(ubyte)[]) "abc");
    ubyte[2] buf;
    auto r = s.read(buf[]);
    assert(r.hasValue && r.value == 2 && buf == [cast(ubyte) 'a', cast(ubyte) 'b']);
    assert(!s.writeAll(cast(const(ubyte)[]) "xy").hasError);
    assert(s.written == cast(const(ubyte)[]) "xy");
    assert(s.remaining == 1);
    ubyte[1] rest;
    auto exact = s.readExact(rest[]);
    assert(!exact.hasError && rest[0] == cast(ubyte) 'c');
    assert(s.read(buf[]).value == 0);
    s.close();
    assert(s.isClosed);
}
