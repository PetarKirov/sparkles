/// What went wrong with a WebSocket, as a value, and the codes that say so to the
/// other side.
module sparkles.websocket.errors;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.text.errors : NoGcHook;

/// Why a side closes. Programs may use 3000 to 4999 for their own reasons.
enum WsCode : ushort
{
    none = 0,                 /// a close frame without a code; never on the wire
    normal = 1000,            ///
    goingAway = 1001,         ///
    protocolError = 1002,     ///
    unsupportedData = 1003,   ///
    invalidPayload = 1007,    /// such as a text that is not UTF-8
    policyViolation = 1008,   ///
    messageTooBig = 1009,     ///
    mandatoryExtension = 1010, ///
    internalError = 1011,     ///
    serviceRestart = 1012,    ///
    tryAgainLater = 1013,     ///
    badGateway = 1014,        ///
}

/// WSC2: whether a close frame may carry it.
bool isSendable(WsCode code) @safe pure nothrow @nogc
    => code >= 1000 && code <= 1003 || code >= 1007 && code <= 1014 || code >= 3000 && code <= 4999;

/// The kinds of failure that callers tell apart.
enum WsErrorKind : ubyte
{
    none,        /// nothing failed
    invalidCall, /// an error of the caller
    refused,     /// the server answered without accepting; `status` holds its answer
    badAnswer,   /// the answer accepts, and not what was asked for
    closed,      /// the other side said goodbye; `code` holds its reason
    truncated,   /// the connection ended without a goodbye
    failed,      /// the other side broke the protocol or a limit; `code` was sent to it
    outOfMemory, /// memory was refused
    noConnection, /// there is no connection to talk on
    cancelled,   /// the caller was cancelled
}

/// A failure. It holds nothing that the other side sent but numbers.
struct WsError
{
    WsErrorKind kind; ///
    WsCode code;      ///
    ushort status;    /// of HTTP
    string rule;      /// what was broken

    ///
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.writers : writeInteger;

        static immutable string[WsErrorKind.max + 1] names = [
            "none", "invalid call", "refused", "bad answer", "closed", "truncated", "failed", "out of memory",
            "no connection", "cancelled",
        ];
        put(w, names[kind]);
        if (rule.length)
        {
            put(w, ": ");
            put(w, rule);
        }
        if (code != WsCode.none)
        {
            put(w, " (code ");
            writeInteger(w, cast(uint) code);
            put(w, ")");
        }
        if (status)
        {
            put(w, " (status ");
            writeInteger(w, cast(uint) status);
            put(w, ")");
        }
    }
}

/// The result of an operation that can fail.
alias WsResult(T) = Expected!(T, WsError, NoGcHook);

/// A successful result.
WsResult!T wsOk(T)(auto ref T value)
{
    import core.lifetime : forward;

    return ok!(WsError, NoGcHook)(forward!value);
}

/// ditto
WsResult!void wsOk() @safe pure nothrow @nogc => ok!(WsError, NoGcHook)();

/// A failure.
WsResult!T wsErr(T)(WsError error) => err!(T, NoGcHook)(error);

/// ditto
package WsResult!void callerErr(string rule) @safe pure nothrow @nogc
    => wsErr!void(WsError(WsErrorKind.invalidCall, rule: rule));

/// WSC2: every code.
@("errors.isSendable")
@safe pure nothrow @nogc unittest
{
    foreach (uint code; 0 .. 5001)
    {
        bool expected = code >= 3000 && code < 5000;
        foreach (known; [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014])
            expected |= code == known;
        assert(isSendable(cast(WsCode) code) == expected);
    }
}

///
@("errors.WsError.toString")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkToString;

    checkToString(WsError(WsErrorKind.failed, WsCode.protocolError, rule: "a reserved bit is set"),
        "failed: a reserved bit is set (code 1002)");
    checkToString(WsError(WsErrorKind.refused, status: 403), "refused (status 403)");
}
