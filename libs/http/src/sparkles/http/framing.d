/**
Where the body of an HTTP/1.1 message ends: the one place that decides it
(section 2 of `docs/specs/http/messages.md`).
*/
module sparkles.http.framing;

import sparkles.http.fields : Fields;
import sparkles.http.syntax : equalsIgnoringCase, isDigit, ListElements;

/// Which side of a connection an engine is.
enum Role : ubyte
{
    client, ///
    server, ///
}

/// How the end of a body is found.
enum BodyEnd : ubyte
{
    none,       /// there is no body
    tunnel,     /// no body, and no message follows: the connection is a tunnel
    length,     /// after a known number of bytes
    chunked,    /// after the last chunk
    connection, /// when the connection ends
    refused,    /// it cannot be told, and the message is not accepted
}

/// The decision about one message.
struct Framing
{
    BodyEnd end;       ///
    ulong length;      /// with `BodyEnd.length`
    bool closes;       /// the connection cannot be used again
    ushort status;     /// with `refused`: what a server answers
    string rule;       /// with `refused`: why
}

/// What the decision needs to know of the request that is received or was sent.
struct RequestKind
{
    bool isHead;    /// its method is `HEAD`
    bool isConnect; /// its method is `CONNECT`
}

/**
Decides about a received message (HM10).

Params:
    role = who receives
    request = the request, or the one that the response answers
    status = the status of a response
    minor = the message's version: 1 for HTTP/1.1, 0 for HTTP/1.0
    fields = the message's fields
*/
Framing bodyLength(Role role, RequestKind request, uint status, uint minor, ref const Fields fields)
    @safe pure nothrow @nogc
{
    static Framing refused(ushort status, string rule) => Framing(BodyEnd.refused, status: status, rule: rule);

    const isResponse = role == Role.client;
    if (isResponse && (request.isHead || status < 200 || status == 204 || status == 304))
        return Framing(BodyEnd.none); // row 1
    if (isResponse && request.isConnect && status < 300)
        return Framing(BodyEnd.tunnel); // row 2

    bool hasCoding, lastIsChunked, hasOther;
    size_t chunked;
    foreach (value; fields.all("Transfer-Encoding"))
        foreach (coding; ListElements(value))
        {
            hasCoding = true;
            lastIsChunked = equalsIgnoringCase(coding, "chunked");
            chunked += lastIsChunked;
            hasOther |= !lastIsChunked;
        }
    const length = contentLength(fields);
    if (hasCoding)
    {
        if (minor == 0) // row 3
            return refused(400, "a transfer coding in an HTTP/1.0 message");
        if (!lastIsChunked || chunked != 1) // row 4
            return refused(400, "the transfer codings do not end in one chunked");
        if (hasOther) // row 5
            return refused(501, "a transfer coding other than chunked");
        if (length.isMissing) // row 7
            return Framing(BodyEnd.chunked);
        if (isResponse) // row 6
            return Framing(BodyEnd.chunked, closes: true);
        return refused(400, "both a transfer coding and a content length");
    }
    if (length.isInvalid) // row 8
        return refused(400, "the content length is invalid, or there are different ones");
    if (!length.isMissing) // row 9
        return Framing(BodyEnd.length, length.value);
    return isResponse ? Framing(BodyEnd.connection, closes: true) : Framing(BodyEnd.none); // row 10
}

/// A message's `Content-Length` (HM11).
struct ContentLength
{
    ulong value;    ///
    bool isMissing; ///
    bool isInvalid; /// not a number, too large, or several that differ
}

/// ditto
ContentLength contentLength(ref const Fields fields) @safe pure nothrow @nogc
{
    ContentLength found = {isMissing: true};
    const(char)[] first;
    foreach (value; fields.all("Content-Length"))
        foreach (element; ListElements(value))
        {
            if (found.isMissing)
            {
                found.isMissing = false;
                first = element;
                found.isInvalid = !readLength(element, found.value);
            }
            else if (element != first)
                found.isInvalid = true;
        }
    return found;
}

// 1 to 19 digits, at most 2^63 - 1.
private bool readLength(scope const(char)[] text, out ulong value) @safe pure nothrow @nogc
{
    if (text.length == 0 || text.length > 19)
        return false;
    foreach (c; text)
    {
        if (!isDigit(c))
            return false;
        value = value * 10 + (c - '0');
    }
    return value <= long.max;
}

version (unittest) private
{
    /// The fields of a message as an engine has them, which a program cannot add.
    bool received(ref Fields fields, scope const(string[2])[] those...) @safe pure nothrow @nogc
    {
        import sparkles.http.fields : Span;

        fields.clear();
        foreach (ref one; those)
        {
            const at = cast(uint) fields.text.length;
            if (!fields.text.put(one[0]) || !fields.text.put(one[1]) || !fields.enter(
                Span(at, cast(uint) one[0].length), Span(at + cast(uint) one[0].length, cast(uint) one[1].length)))
                return false;
        }
        return true;
    }
}

/// HM10: the table of the specification, for the whole product of its columns.
/// The expectation is written from the table and not from the code.
@("framing.bodyLength.table")
@safe pure nothrow @nogc unittest
{
    static struct Coding
    {
        string[] values;
        bool valid, known; // rows 4 and 5
    }

    static struct Length
    {
        string[] values;
        bool valid;
    }

    static immutable Coding[] codings = [
        {null, true, true}, {["chunked"], true, true}, {["Chunked"], true, true},
        {["gzip, chunked"], true, false}, {["gzip", "chunked"], true, false},
        {["chunked, gzip"], false}, {["chunked, chunked"], false}, {["chunked", "chunked"], false},
        {["identity"], false}, {[""], false}, {["chunked,"], false}, {["chunked;q=1"], false}, {["xchunked"], false},
    ];
    static immutable Length[] lengths = [
        {null, true}, {["5"], true}, {["5, 5"], true}, {["5", "5"], true}, {["0"], true},
        {["5, 6"], false}, {["5", "6"], false}, {["05", "5"], false}, {["+5"], false}, {["-5"], false},
        {["5 5"], false}, {["5,"], false}, {[""], false}, {["0x5"], false}, {["9223372036854775808"], false},
    ];

    Fields fields;
    foreach (role; [Role.client, Role.server])
        foreach (kind; [RequestKind(), RequestKind(isHead: true), RequestKind(isConnect: true)])
            foreach (status; [100, 199, 200, 204, 299, 300, 304, 404, 599])
                foreach (minor; 0 .. 2)
                    foreach (ref coding; codings)
                        foreach (ref length; lengths)
                        {
                            string[2][4] all;
                            size_t n;
                            foreach (value; length.values)
                                all[n++] = ["content-length", value];
                            foreach (value; coding.values)
                                all[n++] = ["Transfer-Encoding", value];
                            assert(received(fields, all[0 .. n]));
                            const got = bodyLength(role, kind, status, minor, fields);

                            const client = role == Role.client;
                            const hasLength = length.values.length != 0;
                            if (client && (kind.isHead || status < 200 || status == 204 || status == 304))
                                assert(got.end == BodyEnd.none);
                            else if (client && kind.isConnect && status < 300)
                                assert(got.end == BodyEnd.tunnel);
                            else if (coding.values.length)
                            {
                                if (minor == 0 || !coding.valid)
                                    assert(got.end == BodyEnd.refused && got.status == 400);
                                else if (!coding.known)
                                    assert(got.end == BodyEnd.refused && got.status == 501);
                                else if (hasLength && !client)
                                    assert(got.end == BodyEnd.refused && got.status == 400);
                                else
                                    assert(got.end == BodyEnd.chunked && got.closes == hasLength);
                            }
                            else if (!length.valid)
                                assert(got.end == BodyEnd.refused && got.status == 400);
                            else if (hasLength)
                                assert(got.end == BodyEnd.length && got.length == (length.values[0] == "0" ? 0 : 5));
                            else
                                assert(got.end == (client ? BodyEnd.connection : BodyEnd.none) && got.closes == client);
                        }
}

/// HM11, HL18: the largest length, and one more.
@("framing.contentLength.edges")
@safe pure nothrow @nogc unittest
{
    Fields fields;
    assert(received(fields, ["Content-Length", "9223372036854775807"]));
    assert(fields.contentLength == ContentLength(long.max));
    assert(received(fields, ["Content-Length", "9999999999999999999"]));
    assert(fields.contentLength.isInvalid);
    assert(received(fields, ["Content-Length", "00000000000000000005"]));
    assert(fields.contentLength.isInvalid);
}
