/**
Rex server endpoints and their canonical spelling.

A Rex server is reached at a Unix socket, a plaintext WebSocket (`ws://`,
`http://`, `tcp://`), a TLS WebSocket (`wss://`, `https://`), or an SSH
host whose Rex socket is forwarded (`ssh://[user@]host[:port][/socket]`).
The parser follows the reference clients: scheme and host names are
case-insensitive, percent escapes in a Unix socket path are decoded, default
HTTP ports are filled in, and an endpoint with a path or query is refused
where the WebSocket URL would silently drop it.
*/
module sparkles.rex.endpoint;

import std.algorithm.searching : canFind, startsWith;
import std.conv : to;
import std.process : environment;
import std.string : indexOf, lastIndexOf, toLower;

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.text.errors : ParseErrorCode;
import sparkles.base.text.percent : decodePercentComponent;
import sparkles.base.text.readers : readInteger;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.ssh : RexSshAccess;

/// The transport an endpoint names.
enum RexScheme : ubyte
{
    unix, /// a local Unix-domain socket
    tcp,  /// plaintext WebSocket over TCP
    tls,  /// WebSocket over TLS
    ssh,  /// a Rex socket on another machine, reached over SSH
}

/// A parsed Rex endpoint.
struct RexEndpoint
{
    RexScheme scheme;
    /// TCP/TLS/SSH host name, lower-cased; empty for `unix`.
    string host;
    /// TCP/TLS/SSH port; 0 when absent.
    ushort port;
    /// Whether the address wrote a port explicitly.
    bool explicitPort;
    /// Unix socket path (percent-decoded), or the SSH socket path.
    string socketPath;
    /// SSH login name, when written.
    string user;
    /// How to log in to an SSH host, which no address says.
    RexSshAccess ssh;

    /// Parses `address` into a canonical endpoint.
    static RexResult!RexEndpoint parse(string address) @safe
    {
        if (address.length == 0)
            return invalid("the endpoint is empty");
        if (hasWhitespace(address))
            return invalid("the endpoint contains whitespace");
        const sep = address.indexOf("://");
        if (sep > 0)
            address = address[0 .. sep].toLower ~ address[sep .. $];

        if (address.startsWith("unix://"))
        {
            auto path = decodePercents(address[7 .. $]);
            if (path.hasError)
                return invalid("the Unix socket path has a malformed percent escape");
            if (path.value.length == 0)
                return invalid("the Unix socket path is empty");
            return RexResult!RexEndpoint(RexEndpoint(RexScheme.unix, socketPath: path.value));
        }
        if (address.startsWith("/"))
            return RexResult!RexEndpoint(RexEndpoint(RexScheme.unix, socketPath: address));
        if (address.startsWith("ssh://"))
            return parseSsh(address[6 .. $]);

        RexScheme scheme;
        ushort defaultPort;
        bool requirePort;
        string rest;
        if (address.startsWith("tcp://"))
        {
            scheme = RexScheme.tcp;
            requirePort = true;
            rest = address[6 .. $];
        }
        else if (address.startsWith("ws://"))
        {
            scheme = RexScheme.tcp;
            defaultPort = 80;
            rest = address[5 .. $];
        }
        else if (address.startsWith("http://"))
        {
            scheme = RexScheme.tcp;
            defaultPort = 80;
            rest = address[7 .. $];
        }
        else if (address.startsWith("wss://"))
        {
            scheme = RexScheme.tls;
            defaultPort = 443;
            rest = address[6 .. $];
        }
        else if (address.startsWith("https://"))
        {
            scheme = RexScheme.tls;
            defaultPort = 443;
            rest = address[8 .. $];
        }
        else
            return invalid("the endpoint must start with unix://, ws://, wss://, http://, https://, tcp:// or ssh://");

        // A WebSocket URL carries no path, query or fragment: the client sets
        // the API path itself. A trailing slash is accepted and dropped.
        const slash = indexOfAnyChar(rest, "/?#");
        if (slash != -1)
        {
            if (rest[slash] != '/' || rest[slash + 1 .. $].length != 0)
                return invalid("the endpoint carries a path, query or fragment; only host[:port] is allowed");
            rest = rest[0 .. slash];
        }
        if (rest.canFind('@'))
            return invalid("the endpoint carries a login name; only ssh:// endpoints take one");

        string host;
        string portText;
        if (rest.startsWith("["))
        {
            const close = rest.indexOf(']');
            if (close == -1)
                return invalid("an IPv6 host is missing its closing bracket");
            host = rest[1 .. close];
            const after = rest[close + 1 .. $];
            if (after.length > 0)
            {
                if (after[0] != ':')
                    return invalid("unexpected text after the IPv6 host");
                portText = after[1 .. $];
            }
        }
        else
        {
            const colon = rest.lastIndexOf(':');
            if (colon != -1)
            {
                host = rest[0 .. colon];
                portText = rest[colon + 1 .. $];
            }
            else
                host = rest;
            if (host.canFind(':'))
                return invalid("an IPv6 host must be written in brackets");
        }
        if (host.length == 0)
            return invalid("the endpoint has no host");
        host = host.toLower;

        ushort port;
        bool explicitPort;
        if (portText.length > 0)
        {
            const parsed = parsePort(portText);
            if (parsed.hasError)
                return invalid(parsed.error.message);
            port = parsed.value;
            explicitPort = true;
        }
        else if (requirePort)
            return invalid("a tcp:// endpoint needs a port");
        else
            port = defaultPort;

        return RexResult!RexEndpoint(RexEndpoint(scheme, host, port, explicitPort));
    }

    /// The address in `REX_SERVER`, when set and non-blank.
    static RexResult!RexEndpoint fromEnv() @safe
    {
        const value = environment.get("REX_SERVER", "");
        if (value.length == 0)
            return rexFail!RexEndpoint(RexErrorKind.config, "REX_SERVER is not set");
        return parse(value);
    }

    /// `REX_SERVER`, else this machine's default Rex socket.
    static RexResult!RexEndpoint discover() @safe
    {
        const value = environment.get("REX_SERVER", "");
        if (value.length > 0)
            return parse(value);
        return localDefault();
    }

    /// The socket a local Rex server listens on by default.
    static RexResult!RexEndpoint localDefault() @safe
    {
        version (OSX)
        {
            const home = environment.get("HOME", "");
            if (home.length == 0)
                return invalid("HOME is not set");
            return RexResult!RexEndpoint(RexEndpoint(RexScheme.unix,
                socketPath: home ~ "/Library/Application Support/rex/server.sock"));
        }
        else version (Posix)
        {
            import core.sys.posix.unistd : getuid;

            const runtime = environment.get("XDG_RUNTIME_DIR", "");
            const dir = runtime.length ? runtime : "/run/user/" ~ getuid().to!string;
            return RexResult!RexEndpoint(RexEndpoint(RexScheme.unix,
                socketPath: dir ~ "/rex/server.sock"));
        }
        else
            return RexResult!RexEndpoint(RexEndpoint(RexScheme.unix, socketPath: "/rex/server.sock"));
    }

    /// The WebSocket URL of `path` on this endpoint (for diagnostics).
    string wsUrl(string path) const @safe pure nothrow
    {
        if (scheme == RexScheme.unix || scheme == RexScheme.ssh)
            return "ws://localhost" ~ path;
        return (scheme == RexScheme.tls ? "wss://" : "ws://") ~ authority ~ path;
    }

    /// The HTTP `Host` header the handshake names.
    string hostHeader() const @safe pure nothrow
    {
        if (scheme == RexScheme.unix || scheme == RexScheme.ssh)
            return "localhost";
        return authority;
    }

    /// `host[:port]`, bracketing IPv6 and omitting a default port.
    string authority() const @safe pure nothrow
    {
        string h = host;
        if (hasAnyChar(h, ":"))
            h = "[" ~ h ~ "]";
        if (!explicitPort || (scheme == RexScheme.tcp && port == 80)
            || (scheme == RexScheme.tls && port == 443))
            return h;
        return h ~ ":" ~ port.to!string;
    }

    /// Canonical spelling: lower-cased scheme and host, default port dropped,
    /// SSH user and socket path kept as written.
    string toString() const @safe
    {
        final switch (scheme)
        {
            case RexScheme.unix:
                return "unix://" ~ socketPath;
            case RexScheme.tcp:
                return "tcp://" ~ authority;
            case RexScheme.tls:
                return "wss://" ~ authority;
            case RexScheme.ssh:
                string s = "ssh://";
                if (user.length)
                    s ~= user ~ "@";
                s ~= (hasAnyChar(host, ":") ? "[" ~ host ~ "]" : host);
                if (explicitPort)
                    s ~= ":" ~ port.to!string;
                s ~= socketPath;
                return s;
        }
    }

    /// Value equality over the canonical fields.
    bool opEquals(const ref RexEndpoint rhs) const @safe pure nothrow @nogc
        => scheme == rhs.scheme && host == rhs.host && port == rhs.port
            && explicitPort == rhs.explicitPort && socketPath == rhs.socketPath
            && user == rhs.user && ssh == rhs.ssh;
}

/// ditto
bool opEquals(const RexEndpoint a, const RexEndpoint b) @safe pure nothrow @nogc
    => a.opEquals(b);

private RexResult!RexEndpoint invalid(string message) @safe pure nothrow @nogc
    => rexFail!RexEndpoint(RexErrorKind.invalidEndpoint, message);

private RexResult!ushort parsePort(string text) @safe pure nothrow @nogc
{
    if (text.length == 0 || text.length > 5)
        return rexFail!ushort(RexErrorKind.invalidEndpoint, "the port is not a number");
    const(char)[] cursor = text;
    auto parsed = readInteger!ushort(cursor);
    if (parsed.hasError)
    {
        if (parsed.error.code == ParseErrorCode.numericOverflow)
            return rexFail!ushort(RexErrorKind.invalidEndpoint, "the port is out of range");
        return rexFail!ushort(RexErrorKind.invalidEndpoint, "the port is not a number");
    }
    if (cursor.length != 0)
        return rexFail!ushort(RexErrorKind.invalidEndpoint, "the port is not a number");
    if (parsed.value == 0)
        return rexFail!ushort(RexErrorKind.invalidEndpoint, "the port is out of range");
    return RexResult!ushort(parsed.value);
}

private RexResult!RexEndpoint parseSsh(string rest) @safe
{
    if (rest.length == 0)
        return invalid("ssh:// needs a host");
    string authority = rest;
    string socketPath;
    const slash = rest.indexOf('/');
    if (slash != -1)
    {
        socketPath = rest[slash .. $];
        authority = rest[0 .. slash];
        if (socketPath.length <= 1 || hasAnyChar(socketPath, "'\"$`\\"))
            return invalid("the SSH socket path must be absolute and unquoted");
    }
    string user;
    const at = authority.lastIndexOf('@');
    if (at != -1)
    {
        user = authority[0 .. at];
        authority = authority[at + 1 .. $];
        if (user.length == 0 || user[0] == '-' || user.canFind(':'))
            return invalid("the SSH login name is malformed");
    }
    if (authority.length == 0)
        return invalid("ssh:// needs a host");

    string host;
    string portText;
    if (authority.startsWith("["))
    {
        const close = authority.indexOf(']');
        if (close == -1)
            return invalid("an IPv6 host is missing its closing bracket");
        host = authority[1 .. close];
        const after = authority[close + 1 .. $];
        if (after.length > 0)
        {
            if (after[0] != ':')
                return invalid("unexpected text after the IPv6 host");
            portText = after[1 .. $];
        }
    }
    else
    {
        const colon = authority.lastIndexOf(':');
        if (colon != -1)
        {
            host = authority[0 .. colon];
            portText = authority[colon + 1 .. $];
        }
        else
            host = authority;
        if (host.canFind(':'))
            return invalid("an IPv6 host must be written in brackets");
    }
    if (host.length == 0 || host[0] == '-')
        return invalid("the SSH host is malformed");

    ushort port;
    bool explicitPort;
    if (portText.length > 0)
    {
        const parsed = parsePort(portText);
        if (parsed.hasError)
            return invalid(parsed.error.message);
        port = parsed.value;
        explicitPort = true;
    }
    return RexResult!RexEndpoint(RexEndpoint(RexScheme.ssh, host.toLower, port,
        explicitPort, socketPath, user));
}

/// Undoes percent escapes.
package RexResult!string decodePercents(string text) @safe
{
    SharedBuffer!(ubyte, 64) buf;
    auto decoded = decodePercentComponent(buf, text);
    if (decoded.hasError)
    {
        const message = decoded.error.code == ParseErrorCode.unexpectedEnd
            ? "truncated percent escape" : "malformed percent escape";
        return rexFail!string(RexErrorKind.invalidEndpoint, message);
    }
    auto bytes = buf[].idup;
    auto s = (() @trusted => cast(string) bytes)();
    return RexResult!string(s);
}

private bool hasWhitespace(string s) @safe pure nothrow @nogc
{
    foreach (c; s)
        if (c <= ' ' || c == '\t' || c == '\n')
            return true;
    return false;
}

private bool hasAnyChar(string s, string chars) @safe pure nothrow @nogc
{
    foreach (c; s)
        foreach (d; chars)
            if (c == d)
                return true;
    return false;
}

private ptrdiff_t indexOfAnyChar(string s, string chars) @safe pure nothrow @nogc
{
    foreach (i, c; s)
        foreach (d; chars)
            if (c == d)
                return cast(ptrdiff_t) i;
    return -1;
}

// Tests.

@("rex.endpoint.parsesUnixAndPercentDecodes")
@system unittest
{
    auto e = RexEndpoint.parse("unix:///a%20b/server.sock");
    assert(e.hasValue, e.error.toString);
    assert(e.value.scheme == RexScheme.unix);
    assert(e.value.socketPath == "/a b/server.sock");
    assert(e.value.wsUrl("/api/control") == "ws://localhost/api/control");
    assert(e.value.toString == "unix:///a b/server.sock");

    auto plus = RexEndpoint.parse("unix:///a+b%2Bc");
    assert(plus.hasValue && plus.value.socketPath == "/a+b+c");

    auto bare = RexEndpoint.parse("/tmp/rex.sock");
    assert(bare.hasValue && bare.value.socketPath == "/tmp/rex.sock");
    assert(RexEndpoint.parse("unix://").hasError);

    foreach (bad; ["unix:///a%", "unix:///a%2", "unix:///a%ZZ", "unix:///a%2G", "unix:///a%G2"])
        assert(RexEndpoint.parse(bad).hasError, bad);
}

@("rex.endpoint.parsesTcpAndTlsWithDefaults")
@system unittest
{
    auto ws = RexEndpoint.parse("ws://Example.COM:7000/");
    assert(ws.hasValue, ws.error.toString);
    assert(ws.value.scheme == RexScheme.tcp && ws.value.host == "example.com"
        && ws.value.port == 7000 && ws.value.explicitPort);
    assert(ws.value.wsUrl("/api/control") == "ws://example.com:7000/api/control");
    assert(ws.value.hostHeader == "example.com:7000");

    auto http = RexEndpoint.parse("http://example.com");
    assert(http.hasValue && http.value.port == 80 && !http.value.explicitPort);
    assert(http.value.toString == "tcp://example.com");

    auto https = RexEndpoint.parse("https://example.com");
    assert(https.hasValue && https.value.scheme == RexScheme.tls && https.value.port == 443);
    assert(https.value.toString == "wss://example.com");

    auto ipv6 = RexEndpoint.parse("ws://[::1]:7000/");
    assert(ipv6.hasValue && ipv6.value.host == "::1" && ipv6.value.wsUrl("/x") == "ws://[::1]:7000/x");

    auto tcp = RexEndpoint.parse("tcp://example.com:7000");
    assert(tcp.hasValue && tcp.value.scheme == RexScheme.tcp && tcp.value.port == 7000);
    assert(RexEndpoint.parse("tcp://example.com").hasError);

    assert(RexEndpoint.parse("ws://example.com:65535").hasValue);
    assert(RexEndpoint.parse("ws://example.com:00001").value.port == 1);
    foreach (bad; ["ws://example.com:0", "ws://example.com:00000", "ws://example.com:65536",
        "ws://example.com:99999", "ws://example.com:12x", "ws://example.com:123456"])
        assert(RexEndpoint.parse(bad).hasError, bad);
}

@("rex.endpoint.parsesSsh")
@system unittest
{
    auto a = RexEndpoint.parse("ssh://ops@box:2222/run/rex/server.sock");
    assert(a.hasValue, a.error.toString);
    assert(a.value.scheme == RexScheme.ssh && a.value.user == "ops"
        && a.value.host == "box" && a.value.port == 2222 && a.value.explicitPort
        && a.value.socketPath == "/run/rex/server.sock");
    assert(a.value.toString == "ssh://ops@box:2222/run/rex/server.sock");
    assert(a.value.wsUrl("/api/control") == "ws://localhost/api/control");

    auto b = RexEndpoint.parse("ssh://[fd7a::1]:22/run/rex.sock");
    assert(b.hasValue && b.value.host == "fd7a::1" && b.value.port == 22);
    assert(b.value.toString == "ssh://[fd7a::1]:22/run/rex.sock");

    foreach (bad; ["ssh://", "ssh://@box", "ssh://-box", "ssh://box/", "ssh://box/a'b", "ssh://box/a b"])
        assert(RexEndpoint.parse(bad).hasError, bad);
}

@("rex.endpoint.rejectsGarbage")
@system unittest
{
    foreach (bad; ["", " ", "unix://", "tcp://host", "tcp://:80", "tcp://host:port",
        "ws://host/path", "https://rex/?token=secret", "https://user@rex", "ftp://rex",
        "ws://[::1", "ws://::1:7000"])
        assert(RexEndpoint.parse(bad).hasError, bad);
}
