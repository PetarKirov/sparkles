/**
What a peer can make this library spend, and where it ends: the rows of the
table in section 7 of `docs/specs/http/SPEC.md` that HTTP/1.1 uses. The names
of $(REF HttpLimit, sparkles,http,errors) carry the numbers of the rows.
*/
module sparkles.http.limits;

import core.time : Duration, hours, msecs, seconds;

import sparkles.http.errors : HttpLimit;

/// What both roles limit.
private mixin template CommonLimits(uint defaultHeadBytes, uint defaultHeadFields, uint defaultIdleSeconds)
{
    /// HL1: the bytes of a head with its line ends, and 32 more for each field.
    uint headBytes = defaultHeadBytes;
    uint headFields = defaultHeadFields; /// HL2
    Duration headTime = 30.seconds;      /// HL3: until a head has been received
    Duration bodyIdleTime = 30.seconds;  /// HL13: without progress on a body
    uint chunkLine = 256;                /// HL15
    uint chunkOverhead = 16 * 1024;      /// HL16: beyond 16 bytes per chunk and twice the data
    uint trailerBytes = 8 * 1024;        /// HL17
    uint trailerFields = 32;             /// ditto
    Duration idleTime = defaultIdleSeconds.seconds; /// HL21
    uint drainBytes = 64 * 1024;         /// HL22: of an unread body, to use the connection again
    Duration drainTime = 2.seconds;      /// ditto
    uint receiveBuffer = 32 * 1024;      /// HL32

    /// The first row whose value is out of its range (HX16), or `none`.
    HttpLimit firstInvalid() const @safe pure nothrow @nogc
    {
        static bool isTime(Duration d) => d >= 1.msecs && d <= 24.hours;

        if (headBytes < 4096)
            return HttpLimit.headBytes;
        if (headFields == 0)
            return HttpLimit.headFields;
        if (!isTime(headTime))
            return HttpLimit.headTime;
        if (!isTime(bodyIdleTime))
            return HttpLimit.bodyIdleTime;
        if (chunkLine == 0)
            return HttpLimit.chunkLine;
        if (chunkOverhead == 0)
            return HttpLimit.chunkOverhead;
        if (trailerBytes == 0 || trailerFields == 0)
            return HttpLimit.trailers;
        if (!isTime(idleTime) || !isTime(drainTime))
            return HttpLimit.idleTime;
        if (receiveBuffer == 0)
            return HttpLimit.receiveBuffer;
        return firstInvalidOfRole();
    }
}

/// The limits of a client.
struct ClientLimits
{
    mixin CommonLimits!(64 * 1024, 256, 60);

    uint interimHeads = 8;          /// HL19: before the final one, sharing `headBytes`
    uint connections = 256;         /// HL23
    uint connectionsPerOrigin = 32; /// ditto
    uint waiting = 1024;            /// HL24: requests that wait for a connection

    private HttpLimit firstInvalidOfRole() const @safe pure nothrow @nogc
    {
        if (interimHeads == 0)
            return HttpLimit.interimHeads;
        if (connections == 0 || connectionsPerOrigin == 0)
            return HttpLimit.connections;
        return waiting == 0 ? HttpLimit.waiting : HttpLimit.none;
    }
}

/// The limits of a server.
struct ServerLimits
{
    mixin CommonLimits!(32 * 1024, 128, 75);

    private HttpLimit firstInvalidOfRole() const @safe pure nothrow @nogc => HttpLimit.none;
}

/// Defaults are valid; each range has its ends.
@("limits.ranges")
@safe pure nothrow @nogc unittest
{
    assert(ClientLimits().firstInvalid == HttpLimit.none && ServerLimits().firstInvalid == HttpLimit.none);
    ClientLimits limits = {headBytes: 4095};
    assert(limits.firstInvalid == HttpLimit.headBytes);
    limits = ClientLimits(headTime: 1.msecs, idleTime: 24.hours);
    assert(limits.firstInvalid == HttpLimit.none);
    limits.headTime = Duration.zero;
    assert(limits.firstInvalid == HttpLimit.headTime);
    limits = ClientLimits(idleTime: 24.hours + 1.msecs);
    assert(limits.firstInvalid == HttpLimit.idleTime);
    limits = ClientLimits(waiting: 0);
    assert(limits.firstInvalid == HttpLimit.waiting);
}
