/**
URLs and origins (section 3 of `docs/specs/http/messages.md`). A URL is parsed
once; everything that decides where a request goes reads its $(LREF Origin).
*/
module sparkles.http.url;

import sparkles.http.errors : callerErr, httpErr, HttpError, HttpErrorKind, httpOk, HttpPhase, HttpResult, Processed;
import sparkles.base.memory_source : MemorySource, SourcedArray;
import sparkles.http.syntax : equalsIgnoringCase, isAlpha, isDigit, isHexDigit, toLower;

///
enum Scheme : ubyte
{
    http,  ///
    https, ///
}

/// The name of a scheme, and the port that it has by default.
string nameOf(Scheme scheme) @safe pure nothrow @nogc => scheme == Scheme.https ? "https" : "http";

/// ditto
ushort defaultPort(Scheme scheme) @safe pure nothrow @nogc => scheme == Scheme.https ? 443 : 80;

/// What a host is written as.
enum HostKind : ubyte
{
    none, ///
    name, ///
    ipv4, ///
    ipv6, ///
}

/// A host in its canonical form (HU2, HU3).
struct Host
{
    private enum longest = 254; // a name of 253 bytes and a final dot

    private ubyte _length;
    HostKind kind; ///
    private char[longest] _text;

@safe pure nothrow @nogc:
    /// In lower case; an IPv6 address without brackets and in the form of RFC 5952.
    const(char)[] text() const return => _text[0 .. _length];

    ///
    bool opEquals(in Host other) const scope => kind == other.kind && text == other.text;

    ///
    size_t toHash() const scope
    {
        size_t hash = 14_695_981_039_346_656_037UL;
        foreach (c; text)
            hash = (hash ^ c) * 1_099_511_628_211UL;
        return hash;
    }

    /// Reads a host as it is in a URL, where an IPv6 address has brackets. A null
    /// result is success, otherwise it says what is wrong.
    private string read(scope const(char)[] written)
    {
        this = Host.init;
        if (written.length == 0)
            return "the host is empty";
        if (written[0] == '[')
            return written[$ - 1] == ']' && readIpv6(written[1 .. $ - 1]) ? null : "the host is not an IPv6 address";

        if (written.length > longest || written.length == longest && written[$ - 1] != '.')
            return "the host is longer than 253 bytes";
        size_t label; // where the last one begins
        foreach (i, c; written)
        {
            if (c == '.')
            {
                if (i == label)
                    return "the host has an empty label";
                if (i + 1 != written.length)
                    label = i + 1;
            }
            else if (!isAlpha(c) && !isDigit(c) && c != '-' && c != '_')
                return "the host has a byte that names cannot have";
            else if (i - label >= 63)
                return "a label of the host is longer than 63 bytes";
            _text[i] = toLower(c);
        }
        _length = cast(ubyte) written.length;
        kind = HostKind.name;

        // Others read `1.2.3`, `0x7f.1` and `127.1.` as addresses too.
        const last = text[label .. $];
        bool numeric = last.length > 1 && last[0] == '0' && last[1] == 'x';
        if (!numeric)
        {
            numeric = true;
            foreach (i, c; last)
                numeric &= isDigit(c) || c == '.' && i != 0;
        }
        if (!numeric)
            return null;
        ubyte[4] address;
        if (!readIpv4(text, address))
            return "the host ends like an IPv4 address and is none";
        kind = HostKind.ipv4;
        return null;
    }

    private bool readIpv6(scope const(char)[] written)
    {
        ushort[8] groups;
        if (!readGroups(written, groups))
            return false;
        write(groups);
        kind = HostKind.ipv6;
        return true;
    }

    // RFC 5952: the longest run of two or more zero groups, the first of equals,
    // becomes `::`.
    private void write(in ushort[8] groups)
    {
        size_t best, bestLength = 1;
        for (size_t i; i < 8;)
        {
            size_t end = i;
            while (end < 8 && groups[end] == 0)
                ++end;
            if (end - i > bestLength)
            {
                best = i;
                bestLength = end - i;
            }
            i = end + 1;
        }
        _length = 0;
        void put(char c)
        {
            _text[_length++] = c;
        }

        for (size_t i; i < 8;)
        {
            if (bestLength > 1 && i == best)
            {
                put(':');
                put(':');
                i += bestLength;
                continue;
            }
            if (i != 0 && !(bestLength > 1 && i == best + bestLength))
                put(':');
            bool started;
            foreach_reverse (shift; 0 .. 4)
            {
                const digit = groups[i] >> shift * 4 & 15;
                started |= digit != 0 || shift == 0;
                if (started)
                    put("0123456789abcdef"[digit]);
            }
            ++i;
        }
    }
}

private uint hexValue(char c) @safe pure nothrow @nogc => isDigit(c) ? c - '0' : (c | 0x20) - 'a' + 10;

private bool readIpv4(scope const(char)[] text, out ubyte[4] address) @safe pure nothrow @nogc
{
    size_t i;
    foreach (n; 0 .. 4)
    {
        if (n != 0 && (i == text.length || text[i++] != '.'))
            return false;
        const from = i;
        uint value;
        while (i < text.length && isDigit(text[i]) && i - from < 3)
            value = value * 10 + (text[i++] - '0');
        // `010` is 8 for some readers and 10 for others.
        if (i == from || value > 255 || i - from > 1 && text[from] == '0')
            return false;
        address[n] = cast(ubyte) value;
    }
    return i == text.length;
}

// An IPv6 address without brackets.
private bool readGroups(scope const(char)[] written, out ushort[8] groups) @safe pure nothrow @nogc
{
    size_t n, gap = size_t.max;
    size_t i;
    if (written.length >= 2 && written[0 .. 2] == "::")
    {
        gap = 0;
        i = 2;
    }
    while (i < written.length)
    {
        if (n == 8)
            return false;
        const from = i;
        uint group;
        while (i < written.length && isHexDigit(written[i]) && i - from < 4)
            group = group * 16 + hexValue(written[i++]);
        if (i < written.length && written[i] == '.')
        {
            ubyte[4] address;
            if (n > 6 || !readIpv4(written[from .. $], address))
                return false;
            groups[n++] = cast(ushort)(address[0] << 8 | address[1]);
            groups[n++] = cast(ushort)(address[2] << 8 | address[3]);
            break;
        }
        if (i == from)
            return false;
        groups[n++] = cast(ushort) group;
        if (i == written.length)
            break;
        if (written[i++] != ':' || i == written.length)
            return false;
        if (written[i] == ':')
        {
            if (gap != size_t.max)
                return false;
            gap = n;
            ++i;
        }
    }
    if (gap == size_t.max ? n != 8 : n == 8)
        return false;
    if (gap != size_t.max)
    {
        const moved = n - gap;
        foreach_reverse (k; 0 .. moved)
        {
            groups[8 - moved + k] = groups[gap + k];
            if (gap + k < 8 - moved)
                groups[gap + k] = 0;
        }
        foreach (k; gap .. 8 - moved)
            groups[k] = 0;
    }
    return true;
}

/// An IP address as bytes: 4, or 16 for IPv6. One of IPv4 that is written as an IPv6
/// address is given as what it is.
package struct IpBytes
{
    private ubyte[16] _bytes;
    private ubyte _length;

@safe pure nothrow @nogc:
    /// Reads an address without brackets; `isSet` is false for anything else.
    static IpBytes read(scope const(char)[] text)
    {
        IpBytes found;
        ubyte[4] four;
        ushort[8] groups;
        if (readIpv4(text, four))
        {
            found._bytes[0 .. 4] = four;
            found._length = 4;
            return found;
        }
        if (!readGroups(text, groups))
            return found;
        foreach (i, group; groups)
        {
            found._bytes[2 * i] = cast(ubyte)(group >> 8);
            found._bytes[2 * i + 1] = cast(ubyte) group;
        }
        found._length = 16;
        static immutable ubyte[12] mapped = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff];
        if (found._bytes[0 .. 12] == mapped)
        {
            const ubyte[4] last = found._bytes[12 .. 16];
            found = IpBytes.init;
            found._bytes[0 .. 4] = last;
            found._length = 4;
        }
        return found;
    }

    ///
    bool isSet() const scope => _length != 0;

    ///
    size_t bits() const scope => 8 * _length;

    /// Whether the first `count` bits are those of `other`, which has the same length.
    bool sharesBits(in IpBytes other, size_t count) const scope
    {
        if (_length != other._length || count > bits)
            return false;
        if (_bytes[0 .. count / 8] != other._bytes[0 .. count / 8])
            return false;
        const rest = count % 8;
        return rest == 0 || (_bytes[count / 8] ^ other._bytes[count / 8]) >> (8 - rest) == 0;
    }

    ///
    bool isLoopback() const scope
    {
        if (_length == 4)
            return _bytes[0] == 127;
        static immutable ubyte[16] one = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
        return _length == 16 && _bytes == one;
    }
}

/// A host and a port as they stand in a URL or a `Host` field; a null result is
/// success. An absent or empty port leaves `port` as it is.
package string readAuthority(scope const(char)[] text, ref Host host, ref ushort port) @safe pure nothrow @nogc
{
    size_t end = text.length;
    foreach_reverse (i, c; text)
    {
        if (c == ':')
        {
            end = i;
            break;
        }
        if (!isDigit(c))
            break;
    }
    if (auto wrong = host.read(text[0 .. end]))
        return wrong;
    if (end + 1 >= text.length)
        return null;
    uint value;
    foreach (c; text[end + 1 .. $])
    {
        value = value * 10 + (c - '0');
        if (value > ushort.max)
            return "the port is larger than 65535";
    }
    if (value == 0)
        return "the port is 0";
    port = cast(ushort) value;
    return null;
}

/**
Where a request goes, and which secrets may go with it: a scheme, a host and a
port. Two are equal when all three are. `example.org.` and `example.org` are
different hosts.
*/
struct Origin
{
    Scheme scheme; ///
    ushort port;   ///
    Host host;     ///

@safe pure nothrow @nogc:
    ///
    bool opEquals(in Origin other) const scope
        => scheme == other.scheme && port == other.port && host == other.host;

    ///
    size_t toHash() const scope => host.toHash() * 31 + port * 2 + scheme;

    ///
    bool isSet() const scope => host.kind != HostKind.none;

    /// Room for $(LREF authority).
    alias AuthorityText = char[Host.longest + 8];

    /// Host and port as in a `Host` field: brackets around an IPv6 address, and
    /// the port only if it is not the default, or always.
    const(char)[] authority(return ref AuthorityText room, bool alwaysPort = false) const scope
    {
        size_t n;
        void put(scope const(char)[] part)
        {
            room[n .. n + part.length] = part;
            n += part.length;
        }

        const bracketed = host.kind == HostKind.ipv6;
        if (bracketed)
            put("[");
        put(host.text);
        if (bracketed)
            put("]");
        if (alwaysPort || port != defaultPort(scheme))
        {
            char[5] digits;
            size_t at = digits.length;
            uint rest = port;
            do
                digits[--at] = cast(char)('0' + rest % 10);
            while ((rest /= 10) != 0);
            put(":");
            put(digits[at .. $]);
        }
        return room[0 .. n];
    }
}

/// An absolute `http` or `https` URL, without its fragment.
struct Url
{
    Origin origin; ///
    private SourcedArray!char _target;
    private uint _pathLength;

@safe pure nothrow @nogc:
    /// The path and, if there is one, the query with its question mark: what a
    /// request for this URL names.
    const(char)[] target() const return scope => _target[];

    /// The path; never empty.
    const(char)[] path() const return scope => _target[][0 .. _pathLength];

    /// Whether there is a question mark, and what follows it.
    bool hasQuery() const scope => _target.length > _pathLength;

    /// ditto
    const(char)[] query() const return scope => hasQuery ? _target[][_pathLength + 1 .. $] : null;
}

private HttpResult!Url refused(string why) @safe pure nothrow @nogc => callerErr!Url(why);

private HttpResult!Url noMemory() @safe pure nothrow @nogc
    => httpErr!Url(HttpError(HttpErrorKind.outOfMemory, HttpPhase.request, Processed.no));

/**
Parses a URL and repairs nothing (HU1, HU2): spaces, backslashes and bytes from
0x80 up are errors, and so are user names and passwords. The segments `.` and
`..` are resolved.
*/
HttpResult!Url parseUrl(scope const(char)[] text, MemorySource memory = MemorySource.init) @safe pure nothrow @nogc
{
    import std.algorithm.mutation : move;

    Url url;
    url._target = SourcedArray!char(memory);
    size_t at = schemeLength(text);
    if (at == 0)
        return refused("the URL has no scheme");
    if (equalsIgnoringCase(text[0 .. at], "https"))
        url.origin.scheme = Scheme.https;
    else if (!equalsIgnoringCase(text[0 .. at], "http"))
        return refused("the scheme is neither http nor https");
    text = text[at + 1 .. $];
    if (text.length < 2 || text[0 .. 2] != "//")
        return refused("the URL names no host");
    text = text[2 .. $];

    at = indexOfAny(text, "/?#");
    foreach (c; text[0 .. at])
        if (c == '@')
            return refused("the URL has user information");
    url.origin.port = defaultPort(url.origin.scheme);
    if (auto wrong = readAuthority(text[0 .. at], url.origin.host, url.origin.port))
        return refused(wrong);
    text = text[at .. $];

    at = indexOfAny(text, "?#");
    const path = text[0 .. at];
    text = text[at .. $];
    at = indexOfAny(text, "#");
    const query = text[0 .. at];
    const fragment = at < text.length ? text[at + 1 .. $] : null;
    if (!isSpelled(path, "/") || !isSpelled(query, "/?[]") || !isSpelled(fragment, "/?"))
        return refused("the URL has a byte that it must write as %XX, or a wrong %XX");

    // At once, so that a long URL leaves no smaller blocks behind.
    if (!url._target.reserve(path.length + query.length + 1) || !putNormalized(url._target, path))
        return noMemory();
    url._pathLength = cast(uint) url._target.length;
    if (!url._target.put(query))
        return noMemory();
    return httpOk(move(url));
}

/**
Resolves a reference, such as the `Location` of a redirect, against the URL of
the request that it answers (HU5).
*/
HttpResult!Url resolveReference(ref const Url base, scope const(char)[] reference,
    MemorySource memory = MemorySource.init) @safe pure nothrow @nogc
{
    if (schemeLength(reference) != 0)
        return parseUrl(reference, memory);

    auto whole = SourcedArray!char(memory);
    bool fits = whole.reserve(Origin.AuthorityText.length + 16 + base.target.length + reference.length)
        && whole.put(nameOf(base.origin.scheme)) && whole.put(":");
    if (reference.length < 2 || reference[0 .. 2] != "//")
    {
        Origin.AuthorityText room;
        fits &= whole.put("//") && whole.put(base.origin.authority(room));
        const at = indexOfAny(reference, "?#");
        if (at == 0)
            fits &= whole.put(reference.length && reference[0] == '?' ? base.path : base.target);
        else if (reference[0] != '/')
        {
            size_t kept = base.path.length;
            while (base.path[kept - 1] != '/')
                --kept;
            fits &= whole.put(base.path[0 .. kept]);
        }
    }
    fits &= whole.put(reference);
    return fits ? parseUrl(whole[], memory) : noMemory();
}

/**
Builds a URL from an origin and from parts that may hold any byte, so that no
part changes the structure (HU6).

Params:
    origin = scheme, host and port
    segments = the segments of the path; `.` and `..` are errors
    query = names and values in turn
*/
HttpResult!Url buildUrl(in Origin origin, scope const(char[])[] segments,
    scope const(char[])[] query = null, MemorySource memory = MemorySource.init) @safe pure nothrow @nogc
in (query.length % 2 == 0, "a query has a value for each name")
{
    import std.algorithm.mutation : move;
    import std.ascii : isAlphaNum;

    Url url;
    url.origin = origin;
    url._target = SourcedArray!char(memory);
    if (!origin.isSet)
        return refused("the origin names no host");

    bool put(scope const(char)[] data)
    {
        foreach (c; data)
        {
            char[3] encoded = ['%', "0123456789ABCDEF"[c >> 4], "0123456789ABCDEF"[c & 15]];
            const plain = isAlphaNum(c) || c == '-' || c == '.' || c == '_' || c == '~';
            if (!(plain ? url._target.put(c) : url._target.put(encoded[])))
                return false;
        }
        return true;
    }

    foreach (segment; segments)
    {
        if (segment == "." || segment == "..")
            return refused("a segment of a path cannot be . or ..");
        if (!url._target.put("/") || !put(segment))
            return noMemory();
    }
    if (segments.length == 0 && !url._target.put("/"))
        return noMemory();
    url._pathLength = cast(uint) url._target.length;
    foreach (i, part; query)
        if (!url._target.put(i == 0 ? '?' : i % 2 ? '=' : '&') || !put(part))
            return noMemory();
    return httpOk(move(url));
}

private @safe pure nothrow @nogc:

// The length of a scheme that a colon follows, or 0.
size_t schemeLength(scope const(char)[] text)
{
    foreach (i, c; text)
    {
        if (c == ':')
            return i;
        if (!isAlpha(c) && (i == 0 || !isDigit(c) && c != '+' && c != '-' && c != '.'))
            return 0;
    }
    return 0;
}

size_t indexOfAny(scope const(char)[] text, string wanted)
{
    foreach (i, c; text)
        foreach (w; wanted)
            if (c == w)
                return i;
    return text.length;
}

// Whether a part has only what RFC 3986 allows in a segment, and `more`.
bool isSpelled(scope const(char)[] part, string more)
{
    for (size_t i; i < part.length; ++i)
    {
        const c = part[i];
        if (isAlpha(c) || isDigit(c))
            continue;
        if (c == '%')
        {
            if (i + 2 >= part.length || !isHexDigit(part[i + 1]) || !isHexDigit(part[i + 2]))
                return false;
            i += 2;
            continue;
        }
        bool known;
        foreach (allowed; "-._~!$&'()*+,;=:@")
            known |= c == allowed;
        foreach (allowed; more)
            known |= c == allowed;
        if (!known)
            return false;
    }
    return true;
}

// RFC 3986 §5.2.4, for a path that is empty or begins with a slash.
bool putNormalized(ref SourcedArray!char into, scope const(char)[] path)
{
    while (path.length)
    {
        size_t end = 1;
        while (end < path.length && path[end] != '/')
            ++end;
        const segment = path[1 .. end];
        const isLast = end == path.length;
        if (segment == "..")
        {
            size_t n = into.length;
            while (n && into[][n - 1] != '/')
                --n;
            into.truncate(n ? n - 1 : 0);
        }
        if (segment == "." || segment == "..")
        {
            if (isLast && !into.put('/'))
                return false;
        }
        else if (!into.put(path[0 .. end]))
            return false;
        path = path[end .. $];
    }
    return into.length != 0 || into.put('/');
}
