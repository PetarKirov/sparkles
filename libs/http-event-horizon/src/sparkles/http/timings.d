/// What an attempt took, and how often a request was tried (HC25, HC36).
module sparkles.http.timings;

import core.time : MonoTime;

import sparkles.event_horizon.address : SockAddr;
import sparkles.http.errors : HttpErrorKind, HttpPhase;

/// The version in which a server answered.
enum HttpVersion : ubyte
{
    none,   /// there is no answer
    http10, ///
    http11, ///
}

/**
When each step of one attempt was done, by the clock of the client. A step that did not
happen, or not yet, has the time `Timings.never`. On a connection that was there already
nothing was resolved or connected.
*/
struct Timings
{
    enum MonoTime never = MonoTime.max; ///

    MonoTime queued = never;       /// the attempt began: it asked for a connection
    MonoTime obtained = never;     /// it has one
    MonoTime resolved = never;     /// the first address of the host, or of its proxy, was known
    MonoTime connected = never;    /// the transport was connected
    MonoTime secured = never;      /// the TLS handshake was complete
    MonoTime headSent = never;     /// the head had left
    MonoTime bodySent = never;     /// the body had left, or there was none
    MonoTime firstByte = never;    /// the first byte of an answer arrived
    MonoTime headReceived = never; /// the final head was complete
    MonoTime bodyReceived = never; /// the end of the response was read

    HttpVersion answeredIn; /// of the final head
    bool isReused;    /// whether the connection had served another request before
    SockAddr address; /// that was connected to: of the server, or of a proxy
}

/// How an attempt ended that another one followed.
struct AttemptEnd
{
    HttpErrorKind kind; /// `none` if it had a response
    HttpPhase phase;    ///
    ushort status;      /// of the response
}

/// The attempts of one call. Going on after a redirect is not a repetition, and counts
/// only as another attempt.
struct Attempts
{
    /// The most attempts that can fail in one call before the next one is final.
    enum size_t most = 16;

    uint count; /// of all, the last one included
    private ubyte _length;
    private AttemptEnd[most] _failed;

@safe pure nothrow @nogc:
    /// Why each one failed that was repeated, in order.
    const(AttemptEnd)[] failed() const return => _failed[0 .. _length];

    package bool canNote() const scope => _length < most;

    package void note(AttemptEnd end) scope
    {
        _failed[_length++] = end;
    }
}
