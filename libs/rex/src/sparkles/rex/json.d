/**
Small helpers over `std.json` for the Rex wire vocabulary. Rex servers add
fields and events; every reader here treats an absent or unexpected field as
its default, so a newer server never makes an older client fail.
*/
module sparkles.rex.json;

import std.json : JSONException, JSONType, JSONValue, parseJSON;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;

/// Parses one JSON text, mapping Phobos' exception to a protocol error.
RexResult!JSONValue parseJson(scope const(char)[] text) @system
{
    try
        return RexResult!JSONValue(parseJSON(text));
    catch (JSONException e)
        return rexFail!JSONValue(RexErrorKind.protocol, "invalid JSON: " ~ e.msg);
}

/// Whether `v` is an object carrying `key`.
bool jsonHas(JSONValue v, string key) @safe
    => v.type == JSONType.object && (key in v) !is null;

/// `v[key]`, or a null JSON value when absent or `v` is not an object.
JSONValue jsonField(JSONValue v, string key) @safe
{
    if (v.type != JSONType.object)
        return JSONValue.init;
    auto p = key in v;
    return p is null ? JSONValue.init : *p;
}

/// A string field, or `fallback` when absent or another type.
string jsonString(JSONValue v, string key, string fallback = null) @safe
{
    auto f = jsonField(v, key);
    return f.type == JSONType.string ? f.str : fallback;
}

/// A signed integer field, or `fallback`.
long jsonLong(JSONValue v, string key, long fallback = 0) @safe
{
    auto f = jsonField(v, key);
    if (f.type == JSONType.integer)
        return f.integer;
    if (f.type == JSONType.uinteger && f.uinteger <= long.max)
        return cast(long) f.uinteger;
    return fallback;
}

/// An unsigned integer field, or `fallback`.
ulong jsonULong(JSONValue v, string key, ulong fallback = 0) @safe
{
    auto f = jsonField(v, key);
    if (f.type == JSONType.uinteger)
        return f.uinteger;
    if (f.type == JSONType.integer && f.integer >= 0)
        return cast(ulong) f.integer;
    return fallback;
}

/// A boolean field, or `fallback`.
bool jsonBool(JSONValue v, string key, bool fallback = false) @safe
{
    auto f = jsonField(v, key);
    if (f.type == JSONType.true_)
        return true;
    if (f.type == JSONType.false_)
        return false;
    return fallback;
}

/// A floating-point field, or `fallback`.
double jsonDouble(JSONValue v, string key, double fallback = 0) @safe
{
    auto f = jsonField(v, key);
    if (f.type == JSONType.float_)
        return f.floating;
    if (f.type == JSONType.integer)
        return cast(double) f.integer;
    if (f.type == JSONType.uinteger)
        return cast(double) f.uinteger;
    return fallback;
}

/// An array field's elements, or an empty slice.
JSONValue[] jsonArray(JSONValue v, string key) @safe
{
    auto f = jsonField(v, key);
    if (f.type != JSONType.array)
        return null;
    return (() @trusted => f.array)();
}

/// A string array field, skipping non-string elements.
string[] jsonStrings(JSONValue v, string key) @safe
{
    string[] out_;
    foreach (e; jsonArray(v, key))
        if (e.type == JSONType.string)
            out_ ~= e.str;
    return out_;
}

// Tests.

@("rex.json.readsFieldsWithoutThrowing")
@system unittest
{
    auto v = parseJson(`{"s":"x","n":7,"u":-3,"b":true,"f":1.5,"a":[1,"two"],"o":{}}`);
    assert(v.hasValue);
    assert(jsonString(v.value, "s") == "x");
    assert(jsonString(v.value, "missing", "d") == "d");
    assert(jsonLong(v.value, "n") == 7);
    assert(jsonLong(v.value, "u") == -3);
    assert(jsonBool(v.value, "b"));
    assert(jsonDouble(v.value, "f") == 1.5);
    assert(jsonStrings(v.value, "a") == ["two"]);
    assert(jsonField(v.value, "o").type == JSONType.object);
    assert(jsonField(v.value, "missing").type == JSONType.null_);

    auto bad = parseJson(`{"s":`);
    assert(bad.hasError && bad.error.kind == RexErrorKind.protocol);
}
