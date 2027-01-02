/**
Rex protocol JSON helpers over `sparkles:wired`.

The wire vocabulary lives in typed records decoded and encoded by Wired; this
module maps Wired failures to Rex protocol errors and carries the few
borrowed-view readers used to inspect discriminators before decoding.
*/
module sparkles.rex.json;

import std.json : JSONValue;

import sparkles.base.text.errors : ParseError;
import sparkles.wired : fromJSON, toJSON, WireInvalid, WireOptional, WireSkip;
import sparkles.wired.json : JsonKind, JsonValue, parseStageError;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;

/// A field that the server may leave out. It writes `null` for some of those,
/// such as the owner of a terminal that has none, and for an empty list.
enum mayBeAbsent = WireOptional(WireSkip.whenDefault, WireInvalid.nullIsAbsent);

/// Decodes JSON text into `T` with Wired.
RexResult!T decodeWire(T)(scope const(char)[] text) @system
{
    auto r = fromJSON!T(text);
    if (r.hasError)
        return rexFail!T(RexErrorKind.protocol, r.error.toString());
    return RexResult!T(r.value);
}

/// Decodes an owned JSON value into `T` with Wired.
RexResult!T decodeWire(T)(JSONValue json) @system
{
    auto r = fromJSON!T(json);
    if (r.hasError)
        return rexFail!T(RexErrorKind.protocol, r.error.toString());
    return RexResult!T(r.value);
}

/// Decodes a borrowed Wired view into `T`; the result owns its strings.
RexResult!T decodeWireView(T)(scope JsonValue view) @system
{
    auto r = fromJSON!T(view);
    if (r.hasError)
        return rexFail!T(RexErrorKind.protocol, r.error.toString());
    return RexResult!T(r.value);
}

/// Encodes `value` as minified JSON text with Wired.
RexResult!string encodeWire(T)(const ref T value) @system
{
    auto r = toJSON(value);
    if (r.hasError)
        return rexFail!string(RexErrorKind.protocol, r.error.toString());
    return RexResult!string(r.value[].idup);
}

/// Materializes a borrowed Wired view as an owned `JSONValue`.
RexResult!JSONValue ownJson(scope JsonValue view) @system
{
    auto r = fromJSON!JSONValue(view);
    if (r.hasError)
        return rexFail!JSONValue(RexErrorKind.protocol, r.error.toString());
    return RexResult!JSONValue(r.value);
}

/// Formats a parse failure as the protocol's invalid-JSON message.
string invalidJson(const ref ParseError e, scope const(char)[] text) @safe
    => "invalid JSON: " ~ parseStageError(e, text).toString();

/// A borrowed object field, or an invalid view when absent or not an object.
JsonValue wireField(JsonValue v, scope const(char)[] key) @safe pure nothrow @nogc
{
    if (v.kind != JsonKind.object)
        return JsonValue.init;
    return v.objectGet(key);
}

/// A borrowed string field, or null when absent or another kind.
const(char)[] wireString(JsonValue v, scope const(char)[] key) @safe pure nothrow @nogc
{
    auto f = wireField(v, key);
    return f.kind == JsonKind.string_ ? f.str : null;
}

/// A borrowed unsigned integer field, or `fallback`.
ulong wireULong(JsonValue v, scope const(char)[] key, ulong fallback = 0)
    @safe pure nothrow @nogc
{
    auto f = wireField(v, key);
    if (f.kind == JsonKind.uinteger)
        return f.uinteger;
    if (f.kind == JsonKind.integer && f.integer >= 0)
        return cast(ulong) f.integer;
    return fallback;
}

// Tests.

@("rex.json.decodesAndEncodesWithWired")
@system unittest
{
    import sparkles.wired : WireName;

    static struct Sample
    {
        @WireName("snake_name") string snakeName;
        @mayBeAbsent int optional;
    }

    auto v = decodeWire!Sample(`{"snake_name":"x","unknown":{"deep":[1,2]}}`);
    assert(v.hasValue, v.error.toString);
    assert(v.value.snakeName == "x" && v.value.optional == 0);

    auto encoded = encodeWire(v.value);
    assert(encoded.hasValue, encoded.error.toString);
    assert(encoded.value == `{"snake_name":"x"}`);

    auto nothing = decodeWire!Sample(`{"snake_name":"x","optional":null}`);
    assert(nothing.hasValue && nothing.value.optional == 0);
    assert(decodeWire!Sample(`{"snake_name":"x","optional":"1"}`).hasError);

    auto bad = decodeWire!Sample(`{"snake_name":`);
    assert(bad.hasError && bad.error.kind == RexErrorKind.protocol);
    auto missing = decodeWire!Sample(`{}`);
    assert(missing.hasError && missing.error.kind == RexErrorKind.protocol);
}
