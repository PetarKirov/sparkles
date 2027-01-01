/**
What went wrong in an exchange, as a value (section 8 of
`docs/specs/http/SPEC.md`).
*/
module sparkles.http.errors;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.text.errors : NoGcHook;

/// The kinds of failure that callers tell apart.
enum HttpErrorKind : ubyte
{
    none,           /// nothing failed
    invalidRequest, /// an error of the caller: URL, method, field or body length
    resolve,        /// no address for the host
    connect,        /// no address could be connected to
    tls,            /// the handshake or the certificate failed
    proxy,          /// the proxy refused or answered wrongly
    protocol,       /// the peer broke the protocol
    limit,          /// a row of the table of limits was exceeded; `limit` names it
    truncated,      /// the message ended before its length, or the connection before a response
    reset,          /// the peer reset the stream or the connection; `code` holds its code
    timeout,        /// a deadline passed; `limit` or `phase` says which
    cancelled,      /// the caller's scope was cancelled
    body_,          /// the caller's body source failed or gave the wrong length
    decoding,       /// compressed data was invalid, or uses a coding that was not offered
    busy,           /// too many requests wait already
    outOfMemory,    /// memory was refused
}

/// When it happened.
enum HttpPhase : ubyte
{
    none,        ///
    request,     /// before anything was sent
    connect,     /// resolution, connection, proxy tunnel, TLS
    sendHead,    /// while the head of this side was sent
    sendBody,    /// while its body was sent
    receiveHead, /// while the peer's head was awaited or received
    receiveBody, /// while the peer's body was received
    idle,        /// between two exchanges
}

/// Whether the peer may have acted on the request (HX19).
enum Processed : ubyte
{
    unknown, /// it may have
    no,      /// it provably has not
    yes,     /// it has answered
}

/// The rows of the table of limits (section 7), by their number.
enum HttpLimit : ubyte
{
    none,
    headBytes = 1,       ///
    headFields = 2,      ///
    headTime = 3,        ///
    bodyIdleTime = 13,   ///
    bodyRate = 14,       ///
    chunkLine = 15,      ///
    chunkOverhead = 16,  ///
    trailers = 17,       ///
    contentLength = 18,  ///
    interimHeads = 19,   ///
    idleTime = 21,       ///
    connections = 23,    ///
    waiting = 24,        ///
    decodedBody = 26,    ///
    redirects = 27,      ///
    requestBody = 28,    ///
    receiveBuffer = 32,  ///
}

/// A failure. It holds no URL, field or content.
struct HttpError
{
    HttpErrorKind kind;  ///
    HttpPhase phase;     ///
    Processed processed; ///
    HttpLimit limit;     /// with `limit`, and with `timeout` if a row names the time
    ushort status;       /// what a server answers to it, or 0
    uint code;           /// with `reset`: the peer's code
    string rule;         /// what was broken, or why

    ///
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.writers : writeInteger;

        static immutable string[HttpErrorKind.max + 1] names = [
            "none", "invalid request", "resolve", "connect", "TLS", "proxy", "protocol", "limit",
            "truncated", "reset", "timeout", "cancelled", "body", "decoding", "busy", "out of memory",
        ];
        put(w, names[kind]);
        if (rule.length)
        {
            put(w, ": ");
            put(w, rule);
        }
        if (limit != HttpLimit.none)
        {
            put(w, " (HL");
            writeInteger(w, cast(uint) limit);
            put(w, ")");
        }
        if (code)
        {
            put(w, ", code ");
            writeInteger(w, code);
        }
    }
}

/// The result of an operation that can fail.
alias HttpResult(T) = Expected!(T, HttpError, NoGcHook);

/// A successful result.
HttpResult!T httpOk(T)(auto ref T value)
{
    import core.lifetime : forward;

    return ok!(HttpError, NoGcHook)(forward!value);
}

/// ditto
HttpResult!void httpOk() @safe pure nothrow @nogc => ok!(HttpError, NoGcHook)();

/// A failure.
HttpResult!T httpErr(T)(HttpError error) => err!(T, NoGcHook)(error);

/// An error of the caller.
package HttpResult!T callerErr(T)(string rule)
    => httpErr!T(HttpError(HttpErrorKind.invalidRequest, HttpPhase.request, Processed.no, rule: rule));

/// An error names its kind, its rule and the limit.
@("errors.HttpError.toString")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkToString;

    checkToString(HttpError(HttpErrorKind.protocol, rule: "a line feed without a carriage return"),
        "protocol: a line feed without a carriage return");
    checkToString(HttpError(HttpErrorKind.limit, limit: HttpLimit.headBytes, rule: "the head is too large"),
        "limit: the head is too large (HL1)");
    checkToString(HttpError(HttpErrorKind.reset, code: 8), "reset, code 8");
}
