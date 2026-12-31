/**
What went wrong in a TLS operation, as a value that keeps its own text
(TLE8 of `docs/specs/tls/SPEC.md`).
*/
module sparkles.tls.errors;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.text.errors : NoGcHook;

/// The kinds of failure that callers tell apart.
enum TlsErrorKind : ubyte
{
    none,             /// nothing failed
    handshake,        /// the handshake failed for a reason not listed below
    untrusted,        /// the peer's certificate does not lead to a trusted authority
    wrongName,        /// the certificate is for another name
    expired,          /// a certificate is not valid at this time
    noCommonProtocol, /// the two sides share no application protocol
    peerAlert,        /// the peer ended the connection with an alert
    protocol,         /// the peer broke the protocol after the handshake
    configuration,    /// an argument or a setting that cannot work
    outOfMemory,      /// an allocation failed
}

/// A failure: its kind, the alert that went with it, and the TLS library's
/// reason. It holds no key, plaintext or certificate.
struct TlsError
{
    /// The longest text; a longer one is cut.
    enum size_t maxText = 160;

    TlsErrorKind kind;
    short alertSent = -1;     /// the alert this side sent, or -1
    short alertReceived = -1; /// the alert the peer sent, or -1
    private ubyte _length;
    private char[maxText] _text;

    ///
    this(TlsErrorKind kind, scope const(char)[] reason) @safe pure nothrow @nogc
    {
        this.kind = kind;
        const n = reason.length < maxText ? reason.length : maxText;
        _text[0 .. n] = reason[0 .. n];
        _length = cast(ubyte) n;
    }

    /// The reason, in the words of whoever found it.
    const(char)[] text() const return @safe pure nothrow @nogc => _text[0 .. _length];

    ///
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.writers : writeInteger;

        static immutable string[TlsErrorKind.max + 1] names = [
            "none", "handshake", "untrusted", "wrong name", "expired", "no common protocol",
            "peer alert", "protocol", "configuration", "out of memory",
        ];
        put(w, names[kind]);
        if (_length)
        {
            put(w, ": ");
            put(w, text);
        }
        if (alertSent >= 0)
        {
            put(w, ", alert sent ");
            writeInteger(w, alertSent);
        }
        if (alertReceived >= 0)
        {
            put(w, ", alert received ");
            writeInteger(w, alertReceived);
        }
    }
}

/// The result of an operation that can fail.
alias TlsResult(T) = Expected!(T, TlsError, NoGcHook);

/// A successful result.
TlsResult!T tlsOk(T)(auto ref T value)
{
    import core.lifetime : forward;

    return ok!(TlsError, NoGcHook)(forward!value);
}

/// A failed result.
TlsResult!T tlsErr(T)(TlsErrorKind kind, scope const(char)[] reason)
    => err!(T, NoGcHook)(TlsError(kind, reason));

/// ditto
TlsResult!T tlsErr(T)(in TlsError error)
    => err!(T, NoGcHook)(TlsError(error));

@("errors.TlsError.keepsItsText")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkToString;

    char[200] reason = 'x';
    auto e = TlsError(TlsErrorKind.untrusted, reason[]);
    reason[] = 'y';
    assert(e.text.length == TlsError.maxText && e.text[0] == 'x' && e.text[$ - 1] == 'x');

    auto alert = TlsError(TlsErrorKind.peerAlert, "handshake failure");
    alert.alertReceived = 40;
    checkToString(alert, "peer alert: handshake failure, alert received 40");
}
