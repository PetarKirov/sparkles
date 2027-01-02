/**
The Rex client's error vocabulary. Every fallible Rex entry point returns
$(LREF RexResult), an $(LREF Expected) whose error is a $(LREF RexError): a
kind for callers to branch on, a message for people, and the API code/status
when the server refused a request.
*/
module sparkles.rex.errors;

import sparkles.base.expected : Expected, err, ok;

/// What went wrong, in a form a caller can switch on.
enum RexErrorKind : ubyte
{
    invalidEndpoint, /// the endpoint string is malformed
    config,          /// a client setting or hello is invalid
    transport,       /// socket, TLS or WebSocket transport failed
    protocol,        /// the peer sent a malformed or unexpected message
    api,             /// the server answered a request with an error
    rejected,        /// a data handshake was rejected
    closed,          /// the connection closed
    timeout,         /// an operation ran out of time
    unavailable,     /// the platform cannot provide a transport
    tooLarge,        /// a message or snapshot exceeded its limit
    cancelled,       /// the program gave the operation up
    denied,          /// the user, an identity check or the platform said no; trying again does not help
}

/// One Rex failure.
struct RexError
{
    RexErrorKind kind;
    string message;
    string code; /// the server's error code, when `kind == api`
    int status;  /// the server's HTTP-like status, when `kind == api`

    /// A one-line rendering for logs and assertion messages.
    string toString() const
    {
        import std.conv : to;

        final switch (kind)
        {
            case RexErrorKind.api:
                return message ~ (code.length ? " [" ~ code ~ ", " ~ status.to!string ~ "]" : "");
            case RexErrorKind.rejected:
                return message ~ (code.length ? " (" ~ code ~ ")" : "");
            case RexErrorKind.invalidEndpoint:
            case RexErrorKind.config:
            case RexErrorKind.transport:
            case RexErrorKind.protocol:
            case RexErrorKind.closed:
            case RexErrorKind.timeout:
            case RexErrorKind.unavailable:
            case RexErrorKind.tooLarge:
            case RexErrorKind.cancelled:
            case RexErrorKind.denied:
                return message;
        }
    }
}

/// A Rex result: the value or a $(LREF RexError).
alias RexResult(T) = Expected!(T, RexError);

/// Builds a failure of `kind` with `message`.
RexError rexError(RexErrorKind kind, string message, string code = null, int status = 0)
    @safe pure nothrow @nogc
{
    return RexError(kind, message, code, status);
}

/// A failure result of `T`.
RexResult!T rexFail(T)(RexErrorKind kind, string message, string code = null, int status = 0)
    @safe pure nothrow @nogc
{
    return err!T(rexError(kind, message, code, status));
}
