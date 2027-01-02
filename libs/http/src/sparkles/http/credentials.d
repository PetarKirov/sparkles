/// Secrets that go with a request (HC28 of `docs/specs/http/client.md`).
module sparkles.http.credentials;

import sparkles.base.memory_source : SourcedArray;
import sparkles.base.text.base_codecs : encodeBase64;

/**
A field that only requests to one origin get. Of its `origin`, a URL, only the scheme, the
host and the port count.

    Credential("https://api.test", "Bearer " ~ token)
*/
struct Credential
{
    const(char)[] origin; ///
    const(char)[] value;  /// as the field has it, with the name of the scheme
    const(char)[] field = "Authorization"; ///
}

/// Writes the value for a name and a password (RFC 7617). False if the name has a colon,
/// which the other side could not tell from the one behind it, or without memory.
bool putBasic(ref SourcedArray!char to, scope const(char)[] user, scope const(char)[] password)
    @safe pure nothrow @nogc
{
    foreach (c; user)
        if (c == ':')
            return false;
    auto plain = SourcedArray!ubyte(to.memory);
    static const(ubyte)[] bytes(return scope const(char)[] text) => cast(const(ubyte)[]) text;
    if (!plain.put(bytes(user)) || !plain.put(bytes(":")) || !plain.put(bytes(password)))
        return false;
    // Whoever gets this memory next has no use for a password.
    scope (exit)
        plain[][] = 0;
    if (!to.put("Basic ") || !to.reserve((plain.length + 2) / 3 * 4))
        return false;
    encodeBase64(to, plain[]);
    return true;
}

/// The examples of RFC 7617.
@("credentials.putBasic")
@safe pure nothrow @nogc unittest
{
    SourcedArray!char value;
    assert(putBasic(value, "Aladdin", "open sesame") && value[] == "Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==");
    value.truncate(0);
    assert(putBasic(value, "test", "123\xc2\xa3") && value[] == "Basic dGVzdDoxMjPCow==");
    value.truncate(0);
    assert(putBasic(value, "", "") && value[] == "Basic Og==");
    assert(!putBasic(value, "a:b", "c"));
}
