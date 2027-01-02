/**
What an observer of a client is told (HC37 of `docs/specs/http/client.md`).

An observer is a value of any type. It has those of the following functions that it
needs, and the others cost nothing:

    void requestStarted(in RequestSeen request);
    void attemptStarted(in RequestSeen request);
    void addFields(in RequestSeen request, ref NewFields fields); // trace context
    void attemptEnded(in AttemptSeen attempt);
    void requestEnded(in AttemptSeen last);
    void connectionOpened(in Origin origin, in Timings timings);
    void connectionClosed(in Origin origin);

They run on the fiber of the client that did the work, and must not wait. A request ends
when its response is dropped, or when it fails. Nothing here holds a field of the program,
the query of a URL, or content.
*/
module sparkles.http.observe;

import sparkles.http.errors : HttpErrorKind, HttpResult;
import sparkles.http.fields : Fields;
import sparkles.http.timings : Timings;
import sparkles.http.url : Origin;

/// A request at the start of an attempt. What it refers to is valid during the call.
struct RequestSeen
{
    ulong number;         /// of the request, from 1 on
    uint attempt;         /// from 1 on
    const(char)[] method; ///
    const(Origin)* origin; ///
    const(char)[] path;   /// without the query
}

/// What came of an attempt.
struct AttemptSeen
{
    ulong number;            /// as in $(LREF RequestSeen)
    uint attempt;            /// ditto
    uint status;             /// of the response, or 0
    HttpErrorKind error;     /// `none` if it did not fail
    const(Timings)* timings; /// valid during the call
}

/// Sees nothing.
struct NoObserver
{
}

/// Where an observer adds fields to an attempt. It cannot see the others, which may be
/// secret.
struct NewFields
{
    private Fields* _to;

    @disable this(this);

    package this(return ref Fields to) @trusted pure nothrow @nogc
    {
        _to = &to;
    }

    /// As $(REF Fields.add, sparkles,http,fields).
    HttpResult!void add(scope const(char)[] name, scope const(char)[] value) @safe pure nothrow @nogc
        => _to.add(name, value);
}
