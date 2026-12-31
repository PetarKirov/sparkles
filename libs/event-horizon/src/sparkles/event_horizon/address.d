/**
Socket addresses (networking.md §2): the library-owned `SockAddr`, a strict
parser and a canonical writer for IP addresses, the classification of an address
by the IANA special-purpose registries, and Unix-domain addresses.

$(B Effects-side module): no ring import and no libc call, so every function
here also works during compilation.
*/
module sparkles.event_horizon.address;

import sparkles.base.text.writers : writeHex, writeInteger;
import sparkles.event_horizon.errors : ErrorKind, IoErrorStage, IoResult, OpKind, ioErr, ioOk;

/// The family of a `SockAddr`, independent of the platform's numbers.
enum AddressFamily : ubyte
{
    none,  /// an empty address
    ipv4,  /// `AF_INET`
    ipv6,  /// `AF_INET6`
    unix,  /// `AF_UNIX`: a path in the file system, or a name on Linux
    other, /// any other family (a test double's key)
}

// The platform's numbers. `sockaddr` begins with a 16-bit family, except where
// a length byte comes first and the family has one byte.
private enum ushort afInet = 2;
private enum ushort afUnix = 1;

version (OSX)
    private enum ushort afInet6 = 30;
else version (iOS)
    private enum ushort afInet6 = 30;
else version (Windows)
    private enum ushort afInet6 = 23;
else version (FreeBSD)
    private enum ushort afInet6 = 28;
else
    private enum ushort afInet6 = 10; // Linux and Android

version (OSX)
    private enum hasLengthByte = true;
else version (iOS)
    private enum hasLengthByte = true;
else version (FreeBSD)
    private enum hasLengthByte = true;
else
    private enum hasLengthByte = false;

private enum uint inetLength = 16;  // sizeof(sockaddr_in)
private enum uint inet6Length = 28; // sizeof(sockaddr_in6)

// `sun_path`, which follows the family. The BSDs have room for four bytes less.
private enum uint unixPathAt = 2;
private enum uint unixPathRoom = hasLengthByte ? 104 : 108;

/// Whether the system has Unix-domain names that are no paths. They begin with
/// a NUL byte.
version (linux)
    private enum bool hasAbstractNames = true;
else
    private enum bool hasAbstractNames = false;

/**
A `sockaddr_storage`-sized value plus its length, owned by this library (SPEC
§4.1): peer backends and test doubles use it without any libc coupling. An IP
address has the layout of the platform's `sockaddr_in` or `sockaddr_in6` (EHN2),
a Unix-domain address that of `sockaddr_un` (EHN46); other families are carried
as raw bytes.
*/
struct SockAddr
{
    ubyte[128] storage; /// raw `sockaddr` bytes (or a test double's key)
    uint len;           /// valid length of `storage`

@safe pure nothrow @nogc:

    /// Builds an IPv4 address from its four bytes in network order.
    static SockAddr fromIpv4(in ubyte[4] address, ushort port)
    {
        SockAddr a;
        a.putHeader(afInet, inetLength, port);
        a.storage[4 .. 8] = address[];
        return a;
    }

    /// Builds an IPv6 address from its sixteen bytes in network order.
    static SockAddr fromIpv6(in ubyte[16] address, ushort port, uint scopeId = 0)
    {
        SockAddr a;
        a.putHeader(afInet6, inet6Length, port);
        a.storage[8 .. 24] = address[]; // after sin6_flowinfo
        foreach (i; 0 .. 4) // sin6_scope_id is in host order
        {
            version (LittleEndian)
                a.storage[24 + i] = cast(ubyte) (scopeId >> (8 * i));
            else
                a.storage[24 + i] = cast(ubyte) (scopeId >> (24 - 8 * i));
        }
        return a;
    }

    private void putHeader(ushort family, uint length, ushort port) scope
    {
        static if (hasLengthByte)
        {
            storage[0] = cast(ubyte) length;
            storage[1] = cast(ubyte) family;
        }
        else version (LittleEndian)
        {
            storage[0] = cast(ubyte) family;
            storage[1] = cast(ubyte) (family >> 8);
        }
        else
        {
            storage[0] = cast(ubyte) (family >> 8);
            storage[1] = cast(ubyte) family;
        }
        storage[2] = cast(ubyte) (port >> 8);
        storage[3] = cast(ubyte) port;
        len = length;
    }

    /// `path` fits: see `unixSocket`.
    private static SockAddr fromUnixPath(in char[] path)
    {
        SockAddr a;
        // The NUL behind a path counts, except behind a name.
        const terminated = path.length > 0 && path[0] != '\0';
        a.putHeader(afUnix, cast(uint) (unixPathAt + path.length + terminated), 0);
        foreach (i, c; path)
            a.storage[unixPathAt + i] = c;
        return a;
    }

const:

    /// The family, `none` for an empty address.
    AddressFamily family()
    {
        if (len < 2)
            return AddressFamily.none;
        static if (hasLengthByte)
            const ushort native = storage[1];
        else version (LittleEndian)
            const ushort native = cast(ushort) (storage[0] | (storage[1] << 8));
        else
            const ushort native = cast(ushort) (storage[1] | (storage[0] << 8));
        if (native == afInet && len >= inetLength)
            return AddressFamily.ipv4;
        if (native == afInet6 && len >= inet6Length)
            return AddressFamily.ipv6;
        if (native == afUnix)
            return AddressFamily.unix;
        return AddressFamily.other;
    }

    /// Whether this is an IPv4 or IPv6 address.
    bool isIp()
        => family == AddressFamily.ipv4 || family == AddressFamily.ipv6;

    /// The port of an IP address; 0 for every other family.
    ushort port()
        => isIp ? cast(ushort) ((storage[2] << 8) | storage[3]) : 0;

    /// The address in network order: 4 bytes, 16 bytes, or none.
    const(ubyte)[] ipBytes() return
    {
        final switch (family)
        {
            case AddressFamily.ipv4: return storage[4 .. 8];
            case AddressFamily.ipv6: return storage[8 .. 24];
            case AddressFamily.none, AddressFamily.unix, AddressFamily.other: return null;
        }
    }

    /**
    The path of a Unix-domain address, or its name with the leading NUL byte.
    Empty for an unnamed socket, such as the connecting end of most
    connections, and for every other family.
    */
    const(char)[] unixPath() return @trusted
    {
        if (family != AddressFamily.unix || len <= unixPathAt)
            return null;
        // Systems differ in whether the length they report counts the NUL.
        const end = len < storage.length ? len : cast(uint) storage.length;
        auto path = cast(const(char)[]) storage[unixPathAt .. end];
        if (path[0] == '\0')
            return hasAbstractNames ? path : null;
        foreach (i, c; path)
            if (c == '\0')
                return path[0 .. i];
        return path;
    }

    /// The IPv6 scope (an interface's number); 0 for every other family.
    uint scopeId()
    {
        if (family != AddressFamily.ipv6)
            return 0;
        uint id;
        foreach (i; 0 .. 4)
        {
            version (LittleEndian)
                id |= uint(storage[24 + i]) << (8 * i);
            else
                id |= uint(storage[24 + i]) << (24 - 8 * i);
        }
        return id;
    }

    /// The same address with another port. Families without one are unchanged.
    SockAddr withPort(ushort port)
    {
        SockAddr a = this;
        if (isIp)
        {
            a.storage[2] = cast(ubyte) (port >> 8);
            a.storage[3] = cast(ubyte) port;
        }
        return a;
    }

    /// IP addresses are equal when family, port, address and scope are;
    /// padding and flow information do not count. Unix-domain addresses are
    /// equal when their paths are, and other families compare their valid bytes.
    bool opEquals(in SockAddr rhs)
    {
        if (family != rhs.family)
            return false;
        if (isIp)
            return port == rhs.port && ipBytes == rhs.ipBytes && scopeId == rhs.scopeId;
        if (family == AddressFamily.unix)
            return unixPath == rhs.unixPath;
        return len == rhs.len && storage[0 .. len] == rhs.storage[0 .. len];
    }

    /// Agrees with `opEquals`.
    size_t toHash()
    {
        // FNV-1a over exactly what equality compares.
        size_t h = 2_166_136_261u;
        void add(scope const(ubyte)[] bytes)
        {
            foreach (b; bytes)
                h = (h ^ b) * 16_777_619u;
        }

        if (family == AddressFamily.unix)
        {
            foreach (c; unixPath)
                h = (h ^ c) * 16_777_619u;
            return h;
        }
        if (!isIp)
        {
            add(storage[0 .. len]);
            return h;
        }
        add(storage[2 .. 4]);
        add(ipBytes);
        return h ^ scopeId;
    }
}

// ── parsing (EHN1) ──────────────────────────────────────────────────────────

/**
Parses an IPv4 address of four decimal fields without leading zeros, or an IPv6
address in the text forms of RFC 4291 §2.2.

Everything else fails with `invalidArgument`: octal, hexadecimal and shortened
IPv4 forms (the system's parser accepts `127.1` and `0177.0.0.1`), brackets, a
zone identifier, and surrounding space. Two parsers that disagree about a host
are how an address filter is bypassed.
*/
IoResult!SockAddr parseIpAddress(in char[] text, ushort port) @safe pure nothrow @nogc
{
    ubyte[4] v4;
    if (parseIpv4(text, v4))
        return ioOk(SockAddr.fromIpv4(v4, port));
    ubyte[16] v6;
    if (parseIpv6(text, v6))
        return ioOk(SockAddr.fromIpv6(v6, port));
    return ioErr!SockAddr(ErrorKind.invalidArgument, OpKind.none, 0,
        IoErrorStage.setup, "not an IP address");
}

/// An IPv4 address that the source spells out; a malformed one is a
/// programmer error. Input from outside goes through $(LREF parseIpAddress).
SockAddr ipv4(in char[] literal, ushort port) @safe pure nothrow @nogc
{
    ubyte[4] address;
    const parsed = parseIpv4(literal, address);
    assert(parsed, "malformed IPv4 literal");
    return SockAddr.fromIpv4(address, port);
}

/// ditto, for IPv6 (without brackets).
SockAddr ipv6(in char[] literal, ushort port) @safe pure nothrow @nogc
{
    ubyte[16] address;
    const parsed = parseIpv6(literal, address);
    assert(parsed, "malformed IPv6 literal");
    return SockAddr.fromIpv6(address, port);
}

/**
The Unix-domain address of `path`.

On Linux and Android a `path` that begins with a NUL byte is a name of the
abstract namespace, which no file stands for. A path that is empty, holds
another NUL byte, or does not fit the system's structure (107 bytes, on macOS
103) fails with `invalidArgument`: cut short, it would name another socket.
*/
IoResult!SockAddr unixSocket(in char[] path) @safe pure nothrow @nogc
{
    static IoResult!SockAddr refused(string why)
        => ioErr!SockAddr(ErrorKind.invalidArgument, OpKind.none, 0, IoErrorStage.setup, why);

    if (path.length == 0)
        return refused("an empty socket path");
    const isName = path[0] == '\0';
    if (isName && (!hasAbstractNames || path.length == 1))
        return refused("a socket path beginning with NUL");
    if (path.length > unixPathRoom - (isName ? 0 : 1))
        return refused("a socket path too long for the system");
    if (!isName)
        foreach (c; path)
            if (c == '\0')
                return refused("a socket path containing NUL");
    return ioOk(SockAddr.fromUnixPath(path));
}

private bool parseIpv4(in char[] text, out ubyte[4] address) @safe pure nothrow @nogc
{
    size_t at;
    foreach (field; 0 .. 4)
    {
        if (field > 0)
        {
            if (at == text.length || text[at] != '.')
                return false;
            ++at;
        }
        const start = at;
        uint value;
        while (at < text.length && text[at] >= '0' && text[at] <= '9' && at - start < 3)
            value = value * 10 + (text[at++] - '0');
        const digits = at - start;
        if (digits == 0 || value > 255 || (digits > 1 && text[start] == '0'))
            return false;
        address[field] = cast(ubyte) value;
    }
    return at == text.length;
}

private bool parseIpv6(in char[] text, out ubyte[16] address) @safe pure nothrow @nogc
{
    size_t at;      // position in `text`
    size_t filled;  // bytes of `address` written
    ptrdiff_t gap = -1; // where `::` stands, in bytes

    if (text.length >= 2 && text[0] == ':' && text[1] == ':')
    {
        gap = 0;
        at = 2;
    }

    while (at < text.length)
    {
        if (filled == 16)
            return false;

        // The last 32 bits may be written as an IPv4 address.
        if (filled <= 12)
        {
            ubyte[4] tail;
            if (parseIpv4(text[at .. $], tail))
            {
                address[filled .. filled + 4] = tail[];
                filled += 4;
                at = text.length;
                break;
            }
        }

        const start = at;
        uint group;
        while (at < text.length && at - start < 4)
        {
            const digit = hexDigit(text[at]);
            if (digit < 0)
                break;
            group = (group << 4) | digit;
            ++at;
        }
        if (at == start)
            return false;
        address[filled++] = cast(ubyte) (group >> 8);
        address[filled++] = cast(ubyte) group;

        if (at == text.length)
            break;
        if (text[at++] != ':')
            return false;
        if (at < text.length && text[at] == ':')
        {
            if (gap >= 0)
                return false;
            gap = filled;
            ++at;
        }
        else if (at == text.length)
            return false; // a single colon at the end
    }

    if (gap < 0)
        return filled == 16;
    if (filled == 16)
        return false; // `::` stands for at least one group

    const tailLength = filled - gap;
    foreach_reverse (i; 0 .. tailLength)
        address[16 - tailLength + i] = address[gap + i];
    address[gap .. 16 - tailLength] = 0;
    return true;
}

private int hexDigit(char c) @safe pure nothrow @nogc
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

// ── writing (EHN3) ──────────────────────────────────────────────────────────

/// Writes the address part of `address`: IPv4 in dotted decimal, IPv6 in the
/// canonical form of RFC 5952. Parsing it returns an equal address when the
/// scope is zero; a scope is not written. Other families write nothing.
void writeIpAddress(Writer)(ref Writer w, in SockAddr address)
{
    final switch (address.family)
    {
        case AddressFamily.ipv4:
            writeDotted(w, address.ipBytes);
            return;
        case AddressFamily.ipv6:
            writeGroups(w, address.ipBytes);
            return;
        case AddressFamily.none, AddressFamily.unix, AddressFamily.other:
            return;
    }
}

/// Writes `address` with its port, an IPv6 address in brackets: `127.0.0.1:80`,
/// `[::1]:443`. A Unix-domain address is written as `unix:/run/x.sock`, a name
/// as `unix:@name`, and an unnamed socket as `unix:`; control bytes and
/// backslashes in it are written as `\xHH`, so that a log line stays one line.
void writeSockAddr(Writer)(ref Writer w, in SockAddr address)
{
    import std.range.primitives : put;

    if (address.family == AddressFamily.unix)
    {
        put(w, "unix:");
        auto path = address.unixPath;
        if (path.length > 0 && path[0] == '\0')
        {
            put(w, "@");
            path = path[1 .. $];
        }
        foreach (c; path)
        {
            char[1] one = c;
            if (c >= ' ' && c != 0x7F && c != '\\')
            {
                put(w, one[]);
                continue;
            }
            static immutable digits = "0123456789abcdef";
            char[4] escaped = ['\\', 'x', digits[c >> 4], digits[c & 15]];
            put(w, escaped[]);
        }
        return;
    }
    if (!address.isIp)
        return;
    const brackets = address.family == AddressFamily.ipv6;
    if (brackets)
        put(w, "[");
    writeIpAddress(w, address);
    put(w, brackets ? "]:" : ":");
    writeInteger(w, address.port);
}

private void writeDotted(Writer)(ref Writer w, scope const(ubyte)[] bytes)
{
    import std.range.primitives : put;

    foreach (i, b; bytes)
    {
        if (i > 0)
            put(w, ".");
        writeInteger(w, uint(b));
    }
}

private void writeGroups(Writer)(ref Writer w, scope const(ubyte)[] bytes)
{
    import std.range.primitives : put;

    ushort[8] groups;
    foreach (i, ref g; groups)
        g = cast(ushort) ((bytes[2 * i] << 8) | bytes[2 * i + 1]);

    // RFC 5952 §5: a known IPv4 form is written as one.
    const mapped = groups[0 .. 5] == [0, 0, 0, 0, 0] && groups[5] == 0xFFFF;
    if (mapped)
    {
        put(w, "::ffff:");
        writeDotted(w, bytes[12 .. 16]);
        return;
    }

    // §4.2: `::` replaces the longest run of zeros, the first of equal ones,
    // and never a single group.
    size_t runStart = 8, runLength = 1;
    for (size_t i = 0; i < 8;)
    {
        size_t end = i;
        while (end < 8 && groups[end] == 0)
            ++end;
        if (end - i > runLength)
        {
            runStart = i;
            runLength = end - i;
        }
        i = end + 1;
    }

    for (size_t i = 0; i < 8;)
    {
        if (i == runStart)
        {
            put(w, "::");
            i += runLength;
            continue;
        }
        if (i > 0 && i != runStart + runLength)
            put(w, ":");
        writeHex(w, uint(groups[i]));
        ++i;
    }
}

// ── reachability (EHN4) ─────────────────────────────────────────────────────

/**
Whether `address` can belong to a host on the public internet.

False for the blocks that the IANA special-purpose registries mark as not
globally reachable, for blocks where they give no answer, for multicast, and for
the deprecated site-local range. An IPv6 address that carries an IPv4 address
must pass for both. Tables: iana-ipv4-special-registry of 2026-12-08 and
iana-ipv6-special-registry of 2025-10-09.
*/
bool isGloballyReachable(in SockAddr address) @safe pure nothrow @nogc
{
    final switch (address.family)
    {
        case AddressFamily.none, AddressFamily.unix, AddressFamily.other:
            return false;
        case AddressFamily.ipv4:
            return lookupBlock(ipv4Blocks, address.ipBytes);
        case AddressFamily.ipv6:
            const bytes = address.ipBytes;
            if (!lookupBlock(ipv6Blocks, bytes))
                return false;
            const embedded = embeddedIpv4(bytes);
            return embedded is null || lookupBlock(ipv4Blocks, embedded);
    }
}

/// The IPv4 address that an IPv6 address carries, or `null`.
private const(ubyte)[] embeddedIpv4(return scope const(ubyte)[] v6) @safe pure nothrow @nogc
{
    static immutable ubyte[12] mapped = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF];
    static immutable ubyte[12] compatible = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    static immutable ubyte[12] nat64 = [0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0];

    if (v6[0 .. 12] == mapped || v6[0 .. 12] == compatible || v6[0 .. 12] == nat64)
        return v6[12 .. 16];
    if (v6[0] == 0x20 && v6[1] == 0x02) // 6to4
        return v6[2 .. 6];
    return null;
}

private struct Block
{
    ubyte[16] prefix;
    ubyte bits;
    bool reachable;
}

/// The verdict of the most specific block; an address in none is reachable.
private bool lookupBlock(scope const Block[] blocks, scope const(ubyte)[] address)
    @safe pure nothrow @nogc
{
    int best = -1;
    bool verdict = true;
    foreach (ref b; blocks)
        if (b.bits > best && matches(b, address))
        {
            best = b.bits;
            verdict = b.reachable;
        }
    return verdict;
}

private bool matches(in Block b, scope const(ubyte)[] address) @safe pure nothrow @nogc
{
    const whole = b.bits / 8, rest = b.bits % 8;
    if (address[0 .. whole] != b.prefix[0 .. whole])
        return false;
    if (rest == 0)
        return true;
    const mask = cast(ubyte) (0xFF << (8 - rest));
    return (address[whole] & mask) == (b.prefix[whole] & mask);
}

private Block block(string prefix, ubyte bits, bool reachable = false) @safe pure nothrow
{
    const parsed = parseIpAddress(prefix, 0);
    Block b = {bits: bits, reachable: reachable};
    const bytes = parsed.value.ipBytes;
    b.prefix[0 .. bytes.length] = bytes[];
    return b;
}

private static immutable Block[] ipv4Blocks = [
    block("0.0.0.0", 8),
    block("10.0.0.0", 8),
    block("100.64.0.0", 10),
    block("127.0.0.0", 8),
    block("169.254.0.0", 16),
    block("172.16.0.0", 12),
    block("192.0.0.0", 24),
    block("192.0.0.9", 32, true),   // Port Control Protocol anycast
    block("192.0.0.10", 32, true),  // TURN anycast
    block("192.0.2.0", 24),
    block("192.31.196.0", 24, true),
    block("192.52.193.0", 24, true),
    block("192.88.99.0", 24),       // deprecated; the registry gives no answer
    block("192.168.0.0", 16),
    block("192.175.48.0", 24, true),
    block("198.18.0.0", 15),
    block("198.51.100.0", 24),
    block("203.0.113.0", 24),
    block("224.0.0.0", 4),          // multicast, from its own registry
    block("240.0.0.0", 4),
];

private static immutable Block[] ipv6Blocks = [
    block("::", 128),
    block("::1", 128),
    block("::ffff:0:0", 96),
    block("64:ff9b::", 96, true),
    block("64:ff9b:1::", 48),
    block("100::", 64),
    block("100:0:0:1::", 64),
    block("2001::", 23),
    block("2001::", 32),            // Teredo; not applicable
    block("2001:1::1", 128, true),
    block("2001:1::2", 128, true),
    block("2001:1::3", 128, true),
    block("2001:2::", 48),
    block("2001:3::", 32, true),
    block("2001:4:112::", 48, true),
    block("2001:10::", 28),         // deprecated; the registry gives no answer
    block("2001:20::", 28, true),
    block("2001:30::", 28, true),
    block("2001:db8::", 32),
    // 2002::/16 (6to4) is decided by the IPv4 address it carries.
    block("2620:4f:8000::", 48, true),
    block("3fff::", 20),
    block("5f00::", 16),
    block("fc00::", 7),
    block("fe80::", 10),
    block("fec0::", 10),            // site-local, deprecated by RFC 3879
    block("ff00::", 8),             // multicast, from its own registry
];

// ── tests ───────────────────────────────────────────────────────────────────

///
@("address.parseIpAddress.examples")
@safe pure nothrow @nogc
unittest
{
    const v4 = parseIpAddress("192.0.2.7", 443);
    assert(v4.value.family == AddressFamily.ipv4);
    assert(v4.value.port == 443);

    const v6 = parseIpAddress("2001:db8::1", 443);
    assert(v6.value.family == AddressFamily.ipv6);

    // The system's parser would read these as 127.0.0.1.
    assert(parseIpAddress("127.1", 80).error.kind == ErrorKind.invalidArgument);
    assert(parseIpAddress("0177.0.0.1", 80).hasError);
}

version (unittest)
{
    // Spellings shared by the tables below.
    private static immutable string[] refusedSpellings = [
        "", " ", ".", ":", ":::", "127.1", "2130706433", "0x7f000001", "0x7f.0.0.1",
        "0177.0.0.1", "127.0.0.01", "00.0.0.0", "1.2.3", "1.2.3.", "1.2.3.4.", ".1.2.3.4",
        "1..2.3", "1.2.3.4.5", "256.1.1.1", "1.2.3.999", "1.2.3.1000", "1.2.3.-4", "+1.2.3.4",
        " 1.2.3.4", "1.2.3.4 ", "1.2.3.4:80", "1.2.3.4\0", "1.2.3.a",
        "[::1]", "::1%lo", "fe80::1%25eth0", "::1 ", " ::1", "::1/128", "::1\0", "::g",
        "1::2::3", ":1", "1:", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:", ":1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7:8::", "::1:2:3:4:5:6:7:8", "1:2:3:4::5:6:7:8",
        "12345::", "00001::", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3", "::1.2.3.4.5", "::1.2.3.04",
        "::1.2.3.4:5", "1.2.3.4::", "::127.1", "::ffff:0x7f.0.0.1",
    ];
}

@("address.parseIpAddress.refused")
@safe pure nothrow @nogc
unittest
{
    foreach (text; refusedSpellings)
    {
        const r = parseIpAddress(text, 1);
        assert(r.hasError, text);
        assert(r.error.kind == ErrorKind.invalidArgument, text);
    }
}

@("address.parseIpAddress.truncations")
@safe pure nothrow @nogc
unittest
{
    // A prefix of a valid address is refused, or is a valid address in its
    // own right; never is it read as the whole one.
    foreach (text; ["192.168.10.250", "2001:db8:1:2:3:4:5:6", "2001:db8::ff00:42:8329",
        "::ffff:192.0.2.128"])
    {
        const whole = parseIpAddress(text, 1).value;
        foreach (cut; 0 .. text.length)
        {
            const r = parseIpAddress(text[0 .. cut], 1);
            assert(r.hasError || r.value != whole);
        }
    }
}

@("address.parseIpAddress.ipv6Forms")
@safe pure nothrow @nogc
unittest
{
    static struct Case
    {
        string text;
        ushort[8] groups;
    }

    // The examples of RFC 4291 §2.2, and the ends of the compressed form.
    static immutable Case[] cases = [
        {"ABCD:EF01:2345:6789:ABCD:EF01:2345:6789",
            [0xABCD, 0xEF01, 0x2345, 0x6789, 0xABCD, 0xEF01, 0x2345, 0x6789]},
        {"2001:DB8:0:0:8:800:200C:417A", [0x2001, 0xDB8, 0, 0, 8, 0x800, 0x200C, 0x417A]},
        {"2001:DB8::8:800:200C:417A", [0x2001, 0xDB8, 0, 0, 8, 0x800, 0x200C, 0x417A]},
        {"FF01::101", [0xFF01, 0, 0, 0, 0, 0, 0, 0x101]},
        {"::1", [0, 0, 0, 0, 0, 0, 0, 1]},
        {"::", [0, 0, 0, 0, 0, 0, 0, 0]},
        {"0:0:0:0:0:0:13.1.68.3", [0, 0, 0, 0, 0, 0, 0x0D01, 0x4403]},
        {"::FFFF:129.144.52.38", [0, 0, 0, 0, 0, 0xFFFF, 0x8190, 0x3426]},
        {"1:2:3:4:5:6:7::", [1, 2, 3, 4, 5, 6, 7, 0]},
        {"::2:3:4:5:6:7:8", [0, 2, 3, 4, 5, 6, 7, 8]},
        {"1:2:3:4:5:6:1.2.3.4", [1, 2, 3, 4, 5, 6, 0x0102, 0x0304]},
        {"0001::", [1, 0, 0, 0, 0, 0, 0, 0]},
    ];
    foreach (ref c; cases)
    {
        const a = parseIpAddress(c.text, 8080);
        assert(!a.hasError, c.text);
        assert(a.value.port == 8080 && a.value.scopeId == 0);
        foreach (i, g; c.groups)
        {
            const bytes = a.value.ipBytes;
            assert(((bytes[2 * i] << 8) | bytes[2 * i + 1]) == g, c.text);
        }
    }
}

version (Posix)
@("address.layout.agreesWithThePlatform")
@system nothrow
unittest
{
    import core.sys.posix.arpa.inet : htons, inet_ntop, inet_pton;
    import core.sys.posix.netinet.in_ : sockaddr_in, sockaddr_in6;
    import core.sys.posix.sys.socket : AF_INET, AF_INET6;
    import std.string : fromStringz, toStringz;

    import sparkles.base.buffer : checkWriter;

    foreach (text; ["0.0.0.0", "127.0.0.1", "255.255.255.255", "192.0.2.33"])
    {
        sockaddr_in native;
        static if (hasLengthByte)
            native.sin_len = native.sizeof;
        native.sin_family = AF_INET;
        native.sin_port = htons(8080);
        assert(inet_pton(AF_INET, text.toStringz, &native.sin_addr) == 1);
        const ours = parseIpAddress(text, 8080).value;
        assert(ours.storage[0 .. ours.len] == (cast(ubyte*) &native)[0 .. native.sizeof]);
    }

    foreach (text; ["::", "::1", "2001:db8::1", "fe80::1:2", "::ffff:192.0.2.1",
        "1:0:0:4:0:0:0:8", "1:2:3:4:5:6:7:8", "2001:db8:0:1:1:1:1:1", "a:0:0:b:0:0:c:d"])
    {
        sockaddr_in6 native;
        static if (hasLengthByte)
            native.sin6_len = native.sizeof;
        native.sin6_family = AF_INET6;
        native.sin6_port = htons(8080);
        assert(inet_pton(AF_INET6, text.toStringz, &native.sin6_addr) == 1);
        const ours = parseIpAddress(text, 8080).value;
        assert(ours.storage[0 .. ours.len] == (cast(ubyte*) &native)[0 .. native.sizeof]);

        char[64] rendered;
        const theirs = inet_ntop(AF_INET6, &native.sin6_addr, rendered.ptr, rendered.length);
        checkWriter!((ref w) => writeIpAddress(w, ours))(fromStringz(theirs).idup);
    }
}

@("address.writeSockAddr.canonical")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;

    checkWriter!((ref w) => writeSockAddr(w, ipv4("127.0.0.1", 80)))("127.0.0.1:80");
    checkWriter!((ref w) => writeSockAddr(w, ipv6("::1", 443)))("[::1]:443");

    // RFC 5952 §4 and §5.
    static immutable string[2][] cases = [
        ["2001:0db8::0001", "2001:db8::1"],
        ["2001:db8:0:0:0:0:2:1", "2001:db8::2:1"],
        ["2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1"],
        ["2001:0:0:1:0:0:0:1", "2001:0:0:1::1"],
        ["2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1"],
        ["2001:DB8::AAAA", "2001:db8::aaaa"],
        ["::ffff:c000:201", "::ffff:192.0.2.1"],
        ["0:0:0:0:0:0:0:0", "::"],
        ["1:0:0:0:0:0:0:0", "1::"],
        ["0:0:0:0:0:0:0:1", "::1"],
        ["0:1:2:3:4:5:6:7", "0:1:2:3:4:5:6:7"],
        ["1:2:3:4:5:6:0:0", "1:2:3:4:5:6::"],
    ];
    foreach (ref c; cases)
    {
        const a = parseIpAddress(c[0], 0).value;
        checkWriter!((ref w) => writeIpAddress(w, a))(c[1]);
        assert(parseIpAddress(c[1], 0).value == a, "round trip");
    }
}

@("address.SockAddr.equality")
@safe pure nothrow @nogc
unittest
{
    auto a = ipv4("127.0.0.1", 80);
    auto b = a;
    b.storage[12] = 0xAA; // sin_zero is padding
    assert(a == b && a.toHash == b.toHash);
    assert(a != ipv4("127.0.0.1", 81));
    assert(a != ipv4("127.0.0.2", 80));
    assert(a.withPort(81) == ipv4("127.0.0.1", 81));

    const zone1 = SockAddr.fromIpv6(ipv6("fe80::1", 0).ipBytes[0 .. 16], 80, 1);
    const zone2 = SockAddr.fromIpv6(ipv6("fe80::1", 0).ipBytes[0 .. 16], 80, 2);
    assert(zone1.scopeId == 1 && zone1 != zone2);

    assert(ipv4("0.0.0.0", 0) != ipv6("::", 0));
    assert(SockAddr.init.family == AddressFamily.none);
    assert(SockAddr.init == SockAddr.init && SockAddr.init.ipBytes is null);

    static assert(ipv4("10.0.0.1", 80).port == 80, "usable at compile time");
    static assert(ipv6("::1", 80).family == AddressFamily.ipv6);
}

/// EHN46: which paths make an address, and what it says.
@("address.unixSocket")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;

    const a = unixSocket("/run/x.sock").value;
    assert(a.family == AddressFamily.unix && !a.isIp && a.port == 0 && a.ipBytes is null);
    assert(a.unixPath == "/run/x.sock");
    assert(a == unixSocket("/run/x.sock").value && a != unixSocket("/run/y.sock").value);
    assert(!isGloballyReachable(a));
    checkWriter!((ref w) => writeSockAddr(w, unixSocket("/run/x.sock").value))("unix:/run/x.sock");
    checkWriter!((ref w) => writeSockAddr(w, unixSocket("a\n\\b").value))(`unix:a\x0a\x5cb`);

    // A length that counts the NUL or does not is the same address.
    SockAddr shorter = a;
    --shorter.len;
    assert(shorter == a && shorter.toHash == a.toHash);

    assert(unixSocket("").error.kind == ErrorKind.invalidArgument);
    assert(unixSocket("a\0b").error.kind == ErrorKind.invalidArgument);
    assert(unixSocket("\0").error.kind == ErrorKind.invalidArgument);
    static immutable char[128] long_ = 'p';
    assert(unixSocket(long_[0 .. unixPathRoom - 1]).value.unixPath.length == unixPathRoom - 1);
    assert(unixSocket(long_[0 .. unixPathRoom]).error.kind == ErrorKind.invalidArgument);

    static if (hasAbstractNames)
    {
        const name = unixSocket("\0name").value;
        assert(name.unixPath == "\0name" && name.len == 7);
        checkWriter!((ref w) => writeSockAddr(w, unixSocket("\0name").value))("unix:@name");
    }
    else
        assert(unixSocket("\0name").error.kind == ErrorKind.invalidArgument);
}

/// EHN46: the layout is the platform's.
version (Posix)
@("address.unixSocket.agreesWithThePlatform")
@system nothrow @nogc
unittest
{
    import core.sys.posix.sys.socket : AF_UNIX;
    import core.sys.posix.sys.un : sockaddr_un;

    const a = unixSocket("/run/x.sock").value;
    const native = cast(const(sockaddr_un)*) a.storage.ptr;
    assert(native.sun_family == AF_UNIX && native.sun_path.length == unixPathRoom);
    assert((cast(const(char)[]) native.sun_path[])[0 .. 12] == "/run/x.sock\0");
    assert(sockaddr_un.sun_path.offsetof == unixPathAt && a.len == unixPathAt + 12);
    static if (hasLengthByte)
        assert(a.storage[0] == a.len);
}

@("address.isGloballyReachable.registryEdges")
@safe pure nothrow @nogc
unittest
{
    static struct Edge
    {
        string first, last; // of the block
        string before, after; // its neighbours, `null` where there is none
        bool inside, outsideBefore = true, outsideAfter = true;
    }

    // Written from the registries by hand, not from the tables under test.
    static immutable Edge[] edges = [
        {"0.0.0.0", "0.255.255.255", null, "1.0.0.0"},
        {"10.0.0.0", "10.255.255.255", "9.255.255.255", "11.0.0.0"},
        {"100.64.0.0", "100.127.255.255", "100.63.255.255", "100.128.0.0"},
        {"127.0.0.0", "127.255.255.255", "126.255.255.255", "128.0.0.0"},
        {"169.254.0.0", "169.254.255.255", "169.253.255.255", "169.255.0.0"},
        {"172.16.0.0", "172.31.255.255", "172.15.255.255", "172.32.0.0"},
        {"192.0.0.0", "192.0.0.8", "191.255.255.255", "192.0.0.9"},
        {"192.0.0.9", "192.0.0.10", "192.0.0.8", "192.0.0.11", true, false, false},
        {"192.0.0.170", "192.0.0.171", "192.0.0.169", "192.0.0.172", false, false, false},
        {"192.0.0.11", "192.0.0.255", "192.0.0.10", "192.0.1.0"},
        {"192.0.2.0", "192.0.2.255", "192.0.1.255", "192.0.3.0"},
        {"192.31.196.0", "192.31.196.255", "192.31.195.255", "192.31.197.0", true},
        {"192.52.193.0", "192.52.193.255", "192.52.192.255", "192.52.194.0", true},
        {"192.88.99.0", "192.88.99.255", "192.88.98.255", "192.88.100.0"},
        {"192.168.0.0", "192.168.255.255", "192.167.255.255", "192.169.0.0"},
        {"192.175.48.0", "192.175.48.255", "192.175.47.255", "192.175.49.0", true},
        {"198.18.0.0", "198.19.255.255", "198.17.255.255", "198.20.0.0"},
        {"198.51.100.0", "198.51.100.255", "198.51.99.255", "198.51.101.0"},
        {"203.0.113.0", "203.0.113.255", "203.0.112.255", "203.0.114.0"},
        {"224.0.0.0", "255.255.255.255", "223.255.255.255", null},

        {"::", "::1", null, null},
        {"::ffff:0.0.0.0", "::ffff:255.255.255.255", null, "::1:0:0:0"},
        {"::ffff:8.8.8.8", "::ffff:8.8.8.8", null, null},
        {"64:ff9b:1::", "64:ff9b:1:ffff:ffff:ffff:ffff:ffff",
            "64:ff9b:0:ffff:ffff:ffff:ffff:ffff", "64:ff9b:2::"},
        {"100::", "100::1:ffff:ffff:ffff:ffff",
            "ff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "100:0:0:2::"},
        {"2001::", "2001:0:ffff:ffff:ffff:ffff:ffff:ffff",
            "2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "2001:1::", false, true, false},
        {"2001:1::1", "2001:1::3", "2001:1::", "2001:1::4", true, false, false},
        {"2001:2::", "2001:2:0:ffff:ffff:ffff:ffff:ffff",
            "2001:1:ffff:ffff:ffff:ffff:ffff:ffff", "2001:2:1::", false, false, false},
        {"2001:3::", "2001:3:ffff:ffff:ffff:ffff:ffff:ffff",
            "2001:2:ffff:ffff:ffff:ffff:ffff:ffff", "2001:4::", true, false, false},
        {"2001:4:112::", "2001:4:112:ffff:ffff:ffff:ffff:ffff",
            "2001:4:111:ffff:ffff:ffff:ffff:ffff", "2001:4:113::", true, false, false},
        {"2001:10::", "2001:1f:ffff:ffff:ffff:ffff:ffff:ffff",
            "2001:f:ffff:ffff:ffff:ffff:ffff:ffff", "2001:20::", false, false, true},
        {"2001:20::", "2001:3f:ffff:ffff:ffff:ffff:ffff:ffff",
            "2001:1f:ffff:ffff:ffff:ffff:ffff:ffff", "2001:40::", true, false, false},
        {"2001:40::", "2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff", null, "2001:200::"},
        {"2001:db8::", "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff",
            "2001:db7:ffff:ffff:ffff:ffff:ffff:ffff", "2001:db9::"},
        {"2620:4f:8000::", "2620:4f:8000:ffff:ffff:ffff:ffff:ffff",
            "2620:4f:7fff:ffff:ffff:ffff:ffff:ffff", "2620:4f:8001::", true},
        {"3fff::", "3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff",
            "3ffe:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "3fff:1000::"},
        {"5f00::", "5f00:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "5eff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "5f01::"},
        {"fc00::", "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "fe00::"},
        {"fe80::", "feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "ff00::", false, true, false},
        {"ff00::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", null, null},
    ];
    static bool reachable(string text) @safe pure nothrow @nogc
        => isGloballyReachable(parseIpAddress(text, 0).value);

    foreach (ref e; edges)
    {
        assert(reachable(e.first) == e.inside, e.first);
        assert(reachable(e.last) == e.inside, e.last);
        if (e.before !is null)
            assert(reachable(e.before) == e.outsideBefore, e.before);
        if (e.after !is null)
            assert(reachable(e.after) == e.outsideAfter, e.after);
    }
}

@("address.isGloballyReachable.embeddedIpv4")
@safe pure nothrow @nogc
unittest
{
    static bool reachable(string text) @safe pure nothrow @nogc
        => isGloballyReachable(parseIpAddress(text, 0).value);

    assert(reachable("64:ff9b::8.8.8.8"));
    assert(!reachable("64:ff9b::127.0.0.1"));
    assert(!reachable("64:ff9b::169.254.169.254"));
    assert(reachable("::8.8.8.8"), "IPv4-compatible");
    assert(!reachable("::10.0.0.1"));
    assert(reachable("2002:808:808::1"), "6to4 of 8.8.8.8");
    assert(!reachable("2002:7f00:1::1"), "6to4 of 127.0.0.1");
    assert(!reachable("2002:c0a8:101::"), "6to4 of 192.168.1.1");
    assert(!reachable("::ffff:8.8.8.8"), "the registry refuses every mapped address");
    assert(!isGloballyReachable(SockAddr.init));
}
