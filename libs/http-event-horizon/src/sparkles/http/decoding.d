/**
Decoding of bodies (HC33 to HC35 of `docs/specs/http/client.md`).

The client depends on no decoder. A program that wants one hands its type over:

    import sparkles.content_coding : Decoder;

    ClientConfig config;
    config.decode!Decoder(maximum: 50 << 20);
*/
module sparkles.http.decoding;

import sparkles.base.memory_source : MemorySource;
import sparkles.http.errors : HttpError, HttpErrorKind, HttpLimit, HttpPhase, Processed;
import sparkles.http.failure : ClientError;
import sparkles.http.fields : Fields;
import sparkles.http.syntax : equalsIgnoringCase, ListElements;

/**
How a client decodes. Made by `ClientConfig.decode` from a type with the operations of
$(REF Decoder, sparkles,content_coding,decoder): `accepted`, `open`, `decode` and
`describe`.
*/
struct Decoding
{
    package const(DecoderType)* type; // null without decoding
    package ulong maximum;

    ///
    static Decoding with_(Decoder)(ulong maximum) @safe pure nothrow @nogc
        => Decoding(&decoderType!Decoder, maximum);
}

package struct DecoderType
{
    string accepted; // for `Accept-Encoding`
    size_t size;
    void function(void* place) @system nothrow @nogc make;
    void function(void* place) @system nothrow @nogc end;
    // False if it does not know the coding.
    bool function(void* place, scope const(char)[] coding, MemorySource, out Failure) @system nothrow @nogc open;
    Step function(void* place, scope const(ubyte)[] input, scope ubyte[] output) @system nothrow @nogc decode;
}

package struct Failure
{
    string rule; // null for none
    bool isMemory;
}

package struct Step
{
    size_t consumed, produced;
    bool isAtEnd, needsInput;
    Failure failure;
}

private static immutable DecoderType decoderType(Decoder) = DecoderType(Decoder.accepted, Decoder.sizeof,
    &Calls!Decoder.make, &Calls!Decoder.end, &Calls!Decoder.open, &Calls!Decoder.decode);

// `@trusted` covers the cast of a place alone; a decoder's own operations are `@safe`.
private template Calls(Decoder)
{
static nothrow @nogc:
    static assert(Decoder.alignof <= 16);

    Decoder* at(void* place) @system => cast(Decoder*) place;

    void make(void* place) @system
    {
        import core.lifetime : emplace;

        emplace(at(place));
    }

    void end(void* place) @system
    {
        endSafely(*at(place));
    }

    bool open(void* place, scope const(char)[] coding, MemorySource memory, out Failure failure) @system
        => openSafely(*at(place), coding, memory, failure);

    Step decode(void* place, scope const(ubyte)[] input, scope ubyte[] output) @system
        => decodeSafely(*at(place), input, output);

    void endSafely(ref Decoder decoder) @safe
    {
        destroy!false(decoder);
    }

    Failure failureOf(E)(E error) @safe
        => error == E.none ? Failure.init : Failure(Decoder.describe(error), error == E.outOfMemory);

    bool openSafely(ref Decoder decoder, scope const(char)[] coding, MemorySource memory, out Failure failure) @safe
    {
        typeof(decoder.decode(null, null).error) error;
        const isKnown = decoder.open(coding, memory, error);
        failure = failureOf(error);
        return isKnown;
    }

    Step decodeSafely(ref Decoder decoder, scope const(ubyte)[] input, scope ubyte[] output) @safe
    {
        const step = decoder.decode(input, output);
        return Step(step.consumed, step.produced, step.isAtEnd, step.needsInput, failureOf(step.error));
    }
}

/// The body of one response on its way through a decoder.
package struct DecodedBody
{
    /// What a step writes at most.
    enum size_t room = 32 * 1024;

    private
    {
        const(DecoderType)* _type; // null while nothing is decoded
        MemorySource _memory;
        ubyte* _block; // the room, and the decoder behind it
        ulong _left;
        const(char)[] _coding; // of the head, which lives as long as the response
        const(ubyte)[] _coded;
        string _wrong;
        bool _hasInput, _hasEnded, _isAtEnd, _hasMore;
    }

    @disable this(this);

@safe nothrow @nogc:
    ~this() @trusted
    {
        if (_block is null)
            return;
        _type.end(_block + room);
        _memory(_block, 0);
        _block = null;
    }

    /// Whether the body is decoded, or has to be and cannot.
    bool isActive() const => _type !is null;

    /// Notes what the head of a response with a body says. What is wrong with it shows
    /// when the body is read.
    void begin(in Decoding decoding, return scope ref const Fields fields, MemorySource memory) @trusted
    {
        size_t count;
        foreach (value; fields.all("Content-Encoding"))
            foreach (coding; ListElements(value))
                if (coding.length != 0 && !equalsIgnoringCase(coding, "identity") && count++ == 0)
                    _coding = coding;
        if (count == 0)
            return;
        _type = decoding.type;
        _left = decoding.maximum;
        _memory = memory;
        if (count > 1)
            _wrong = "the body has more than one coding";
    }

    /// Whether the next step needs something from $(LREF give).
    bool needsInput() const => _wrong is null && !_hasMore && _coded.length == 0 && !_hasEnded;

    /// The next coded bytes, which stay until they are asked for again; empty at the end.
    void give(return scope const(ubyte)[] coded) @trusted
    in (needsInput)
    {
        _coded = coded;
        _hasEnded = coded.length == 0;
        _hasInput |= !_hasEnded;
    }

    /// Whether everything was decoded.
    bool isOver() const => _hasEnded && !_hasMore;

    /// Decodes a piece, which stays until the next step. It may be empty.
    const(ubyte)[] step(ref ClientError why) return @trusted
    {
        const(ubyte)[] fail(string rule, HttpErrorKind kind = HttpErrorKind.decoding, HttpLimit limit = HttpLimit.none)
        {
            why = ClientError(HttpError(kind, HttpPhase.receiveBody, Processed.yes, limit, rule: rule));
            return null;
        }

        const(ubyte)[] failAs(in Failure failure)
            => fail(failure.rule, failure.isMemory ? HttpErrorKind.outOfMemory : HttpErrorKind.decoding);

        if (_wrong !is null)
            return fail(_wrong);
        if (isOver)
            return _hasInput && !_isAtEnd ? fail("the coded data ends too early") : null;
        if (_block is null)
        {
            _block = cast(ubyte*) _memory(null, room + _type.size);
            if (_block is null)
                return fail("no memory to decode with", HttpErrorKind.outOfMemory);
            _type.make(_block + room);
            Failure failure;
            if (!_type.open(_block + room, _coding, _memory, failure))
                return fail("the body has a coding that was not offered");
            if (failure.rule !is null)
                return failAs(failure);
        }
        const got = _type.decode(_block + room, _coded, _block[0 .. room]);
        _coded = _coded[got.consumed .. $];
        _hasMore = !got.needsInput;
        _isAtEnd = got.isAtEnd;
        // HC35: before anybody sees more than the maximum.
        if (got.produced > _left)
            return fail("the decoded body is longer than the program accepts", HttpErrorKind.limit,
                HttpLimit.decodedBody);
        _left -= got.produced;
        if (got.failure.rule !is null)
            return failAs(got.failure);
        return _block[0 .. got.produced];
    }
}
