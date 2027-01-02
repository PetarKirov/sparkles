/// What a request's body can come from (HC10).
module sparkles.http.body_source;

import sparkles.event_horizon.errors : ioOk, IoResult;
import sparkles.http.http1 : BodySize;

/**
A source of a body. `length` is how long it is, or `BodySize.unknown`. `next`
returns the next piece and lends it until the following call, and an empty one at
the end. It may park, must end when its fiber is interrupted, and is `nothrow`: a
failure is an error that it returns.

Optional operations: `rewind()` makes the body replayable, and `released(n)` is told
how many bytes the connection no longer needs. A source whose `next` never waits
says so with `enum isImmediate = true`, and its first piece goes together with
the head.
*/
enum bool isBodySource(S) = __traits(compiles, (ref S s) nothrow {
    BodySize size = s.length;
    auto piece = s.next;
    bool failed = piece.hasError;
    const(ubyte)[] bytes = piece.value;
    static if (__traits(hasMember, S, "rewind"))
        s.rewind();
    static if (__traits(hasMember, S, "released"))
        s.released(size_t.init);
});

/// Bytes in memory as a body.
struct BytesBody
{
    private const(ubyte)[] _all, _rest;

@safe pure nothrow @nogc:
    enum isImmediate = true; ///

    ///
    this(return scope const(ubyte)[] bytes)
    {
        _all = _rest = bytes;
    }

    /// ditto
    this(return scope const(char)[] text)
    {
        this(cast(const(ubyte)[]) text);
    }

    ///
    BodySize length() const scope => BodySize.of(_all.length);

    ///
    IoResult!(const(ubyte)[]) next() return scope
    {
        const(ubyte)[] piece = _rest;
        _rest = null;
        return ioOk(piece);
    }

    ///
    void rewind() scope
    {
        _rest = _all;
    }
}

static assert(isBodySource!BytesBody);

/// Every operation has to be `nothrow`.
@("body_source.nothrow")
@safe unittest
{
    static struct Throws(string which)
    {
        BytesBody bytes;
        alias bytes this;

        mixin("auto ", which, " { if (bytes.length == BodySize.none) throw new Exception(null); return bytes.", which, "; }");
    }

    static assert(!isBodySource!(Throws!"next()") && !isBodySource!(Throws!"rewind()"));
}

@("body_source.BytesBody")
@safe pure nothrow @nogc unittest
{
    auto source = BytesBody("abc");
    assert(source.length == BodySize.of(3));
    foreach (_; 0 .. 2)
    {
        assert(source.next.value == "abc" && source.next.value.length == 0);
        source.rewind();
    }
}
