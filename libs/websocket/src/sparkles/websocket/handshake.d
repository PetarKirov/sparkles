/**
The rules of the handshake (section 3 of `docs/specs/websocket/SPEC.md`). HTTP
carries it, and this module knows no HTTP library: it reads the fields of a head
through `get(name)`, whose result has `count` and `value`, and `all(name)`, which
gives the values of all fields with a name.
*/
module sparkles.websocket.handshake;

import sparkles.websocket.errors : WsCode, WsError, WsErrorKind;

/// What only a client sends, as 16 random bytes in base64 (WSH1).
struct WsKey
{
    private char[24] _text;

@safe pure nothrow @nogc:
    /// The bytes come from the system's secure random source, new for each attempt.
    this(in ubyte[16] random)
    {
        encode(random[], _text[]);
    }

    /// The value of `Sec-WebSocket-Key`.
    const(char)[] text() const return => _text[];
}

/// Room for what answers a key.
alias WsAcceptText = char[28];

/// The value of `Sec-WebSocket-Accept` for a key.
const(char)[] acceptFor(scope const(char)[] key, return ref WsAcceptText room) @safe pure nothrow @nogc
{
    import std.digest.sha : SHA1;

    SHA1 sha;
    sha.start();
    sha.put(cast(const(ubyte)[]) key);
    sha.put(cast(immutable(ubyte)[]) "258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    const digest = sha.finish();
    encode(digest[], room[]);
    return room[];
}

/// The example of RFC 6455 §1.3.
@("handshake.acceptFor.rfc6455")
@safe pure nothrow @nogc unittest
{
    WsAcceptText room;
    assert(acceptFor("dGhlIHNhbXBsZSBub25jZQ==", room) == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    assert(WsKey(cast(immutable(ubyte)[16]) "the sample nonce").text == "dGhlIHNhbXBsZSBub25jZQ==");
}

/// WSH1: whether names are tokens and each occurs once, as a list of protocols has to.
bool areProtocols(scope const(char[])[] names) @safe pure nothrow @nogc
{
    foreach (i, name; names)
    {
        if (!isToken(name))
            return false;
        foreach (other; names[0 .. i])
            if (other == name)
                return false;
    }
    return true;
}

/**
WSH2: reads the answer to an accepted upgrade.

Params:
    fields = the fields of the answer
    key = the key that was sent
    offered = the protocols that were sent
    isOptional = whether the conversation may go on without one of them
    chosen = the index of the protocol, or `offered.length` for none
*/
WsError checkAnswer(Fields)(scope ref const Fields fields, scope ref const WsKey key,
    scope const(char[])[] offered, bool isOptional, out size_t chosen)
{
    static WsError bad(string rule) => WsError(WsErrorKind.badAnswer, rule: rule);

    chosen = offered.length;
    WsAcceptText room;
    const accept = fields.get("Sec-WebSocket-Accept");
    if (accept.count != 1 || accept.value != acceptFor(key.text, room))
        return bad("Sec-WebSocket-Accept is missing, repeated or wrong");
    if (fields.get("Sec-WebSocket-Extensions").count != 0)
        return bad("the server names an extension that was not offered");
    const protocol = fields.get("Sec-WebSocket-Protocol");
    if (protocol.count == 0)
        return isOptional || offered.length == 0 ? WsError.init : bad("the server chose none of the protocols");
    if (protocol.count == 1)
        foreach (i, name; offered)
            if (name == protocol.value)
            {
                chosen = i;
                return WsError.init;
            }
    return bad("the server names a protocol that was not offered, or several");
}

/// WSH3: reads a request. A `status` in the result is the answer that refuses it;
/// with 426 goes the field `Sec-WebSocket-Version: 13`.
WsError checkRequest(Fields)(scope ref const Fields fields)
{
    static WsError bad(ushort status, string rule) => WsError(WsErrorKind.refused, status: status, rule: rule);

    const version_ = fields.get("Sec-WebSocket-Version");
    if (version_.count != 1 || version_.value != "13")
        return bad(426, "the version is not 13");
    const key = fields.get("Sec-WebSocket-Key");
    if (key.count != 1 || !isKey(key.value))
        return bad(400, "Sec-WebSocket-Key is missing, repeated or not 16 bytes");
    foreach (list; fields.all("Sec-WebSocket-Protocol"))
        foreach (name; ProtocolNames(list))
            if (!isToken(name))
                return bad(400, "a protocol's name has a byte that names cannot have");
    return WsError.init;
}

/// The protocols that one value of `Sec-WebSocket-Protocol` offers.
struct ProtocolNames
{
    private const(char)[] _rest;
    private bool _isOver;

@safe pure nothrow @nogc:
    ///
    this(return scope const(char)[] list)
    {
        _rest = list;
    }

    ///
    bool empty() const scope => _isOver;

    ///
    const(char)[] front() const return scope
    {
        size_t from, to;
        while (to < _rest.length && _rest[to] != ',')
            ++to;
        while (from < to && (_rest[from] == ' ' || _rest[from] == '\t'))
            ++from;
        while (to > from && (_rest[to - 1] == ' ' || _rest[to - 1] == '\t'))
            --to;
        return _rest[from .. to];
    }

    ///
    void popFront() scope
    {
        foreach (i, c; _rest)
            if (c == ',')
            {
                _rest = _rest[i + 1 .. $];
                return;
            }
        _isOver = true;
    }
}

/**
WSH4: decides whose pages may open a WebSocket. `origin` is the value of the field
`Origin`, or null without one, and `host` the value of `Host`. A request with
several `Origin` fields is refused before it is asked.
*/
enum bool isOriginPolicy(Policy) = is(typeof((ref Policy policy, scope const(char)[] text) @safe {
    bool allowed = policy(text, text);
}));

/// Allows the pages of these origins, each written like `https://example.org`, and
/// programs that are no browsers.
struct AllowOrigins
{
    const(string)[] origins; ///

    /// A constructor, because LDC 1.42 takes a struct literal for a call of `opCall`.
    this(return scope const(string)[] origins) @safe pure nothrow @nogc
    {
        this.origins = origins;
    }

    ///
    bool opCall(scope const(char)[] origin, scope const(char)[] host) const scope @safe pure nothrow @nogc
    {
        if (origin is null)
            return true;
        foreach (allowed; origins)
            if (equalsIgnoringCase(allowed, origin))
                return true;
        return false;
    }
}

/// Allows pages of the host that the request names, and programs that are no browsers.
struct AllowSameHost
{
    ///
    bool opCall(scope const(char)[] origin, scope const(char)[] host) const scope @safe pure nothrow @nogc
    {
        if (origin is null)
            return true;
        foreach (scheme; ["http://", "https://"])
            if (origin.length > scheme.length && equalsIgnoringCase(origin[0 .. scheme.length], scheme))
                return equalsIgnoringCase(origin[scheme.length .. $], host);
        return false;
    }
}

private @safe pure nothrow @nogc:

immutable string digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

void encode(scope const(ubyte)[] bytes, scope char[] to)
in (to.length == (bytes.length + 2) / 3 * 4)
{
    size_t n;
    for (size_t i; i < bytes.length; i += 3)
    {
        const have = bytes.length - i;
        const uint word = bytes[i] << 16 | (have > 1 ? bytes[i + 1] << 8 : 0) | (have > 2 ? bytes[i + 2] : 0);
        to[n++] = digits[word >> 18];
        to[n++] = digits[word >> 12 & 63];
        to[n++] = have > 1 ? digits[word >> 6 & 63] : '=';
        to[n++] = have > 2 ? digits[word & 63] : '=';
    }
}

// The base64 form of 16 bytes: 22 digits, of which the last has 4 zero bits.
bool isKey(scope const(char)[] text)
{
    if (text.length != 24 || text[22 .. 24] != "==")
        return false;
    foreach (c; text[0 .. 22])
        if (valueOf(c) < 0)
            return false;
    return (valueOf(text[21]) & 15) == 0;
}

// What a digit of base64 stands for, or -1.
int valueOf(char c)
    => c >= 'A' && c <= 'Z' ? c - 'A'
    : c >= 'a' && c <= 'z' ? c - 'a' + 26
    : c >= '0' && c <= '9' ? c - '0' + 52
    : c == '+' ? 62
    : c == '/' ? 63 : -1;

bool isToken(scope const(char)[] name)
{
    foreach (c; name)
    {
        bool known = c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9';
        foreach (other; "!#$%&'*+-.^_`|~")
            known |= c == other;
        if (!known)
            return false;
    }
    return name.length != 0;
}

bool equalsIgnoringCase(scope const(char)[] a, scope const(char)[] b)
{
    static char lower(char c) => c >= 'A' && c <= 'Z' ? cast(char)(c | 0x20) : c;

    if (a.length != b.length)
        return false;
    foreach (i, c; a)
        if (lower(c) != lower(b[i]))
            return false;
    return true;
}
