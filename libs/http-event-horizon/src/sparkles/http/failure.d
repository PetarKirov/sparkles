/// Why an exchange failed, with what the transport or TLS said (HX18).
module sparkles.http.failure;

import sparkles.base.expected : err, Expected, ok;
import sparkles.event_horizon.errors : ErrorKind, IoError, NoGcHook;
import sparkles.http.errors : HttpError, HttpErrorKind, HttpLimit, HttpPhase, Processed;
import sparkles.http.timings : Attempts;
import sparkles.tls.errors : TlsError, TlsErrorKind;

/// A failure of the client. It holds no URL, field or content.
struct ClientError
{
    HttpError http; /// what failed, when, and whether the server may have acted
    alias http this;
    IoError io;     /// what the transport said; of no operation if it said nothing
    TlsError tls;   /// what TLS said; of the kind `none` if it said nothing
    Attempts attempts; /// how often the request was tried (HC25)

    ///
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.writers : writeEnumMemberName, writeInteger;

        http.toString(w);
        if (io != IoError.init)
        {
            put(w, "; transport: ");
            if (io.context.length)
                put(w, io.context);
            else
                writeEnumMemberName(w, io.kind);
        }
        if (tls.kind != TlsErrorKind.none)
        {
            put(w, "; TLS: ");
            tls.toString(w);
        }
        if (attempts.count > 1)
        {
            put(w, "; attempts: ");
            writeInteger(w, attempts.count);
        }
    }
}

/// The result of an operation that can fail.
alias ClientResult(T) = Expected!(T, ClientError, NoGcHook);

/// A successful result, also for functions of the program that pass results on.
ClientResult!T clientOk(T)(auto ref T value)
{
    import core.lifetime : forward;

    return ok!(ClientError, NoGcHook)(forward!value);
}

/// ditto
ClientResult!void clientOk() @safe pure nothrow @nogc => ok!(ClientError, NoGcHook)();

/// A failure.
ClientResult!T clientErr(T)(in ClientError error) => err!(T, NoGcHook)(ClientError(error.http, error.io, error.tls, error.attempts));

/// A failure before anything was sent.
package ClientError unsent(HttpErrorKind kind, string rule, HttpPhase phase = HttpPhase.request,
    IoError io = IoError.init) @safe pure nothrow @nogc
    => ClientError(HttpError(kind, phase, Processed.no, rule: rule), io);
