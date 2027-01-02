/**
Which proxy a request goes through (section 7 of `docs/specs/http/client.md`). Nothing here
reads the environment: `proxyFromEnvironment` of the client does, with these rules.
*/
module sparkles.http.proxy;

import sparkles.base.memory_source : MemorySource, SourcedArray;
import sparkles.http.credentials : putBasic;
import sparkles.http.errors : callerErr, httpErr, HttpError, HttpErrorKind, httpOk, HttpPhase, HttpResult, Processed;
import sparkles.http.syntax : equalsIgnoringCase, isHexDigit, toLower, trimmed;
import sparkles.http.url : defaultPort, IpBytes, HostKind, Origin, readAuthority, Scheme;

/// A proxy that is spoken to in clear text, and what it is told about the user.
struct Proxy
{
    Origin origin; ///
    private SourcedArray!char _authorization;

@safe pure nothrow @nogc:
    ///
    bool isSet() const scope => origin.isSet;

    /// The value of `Proxy-Authorization`, or nothing.
    const(char)[] authorization() const return scope => _authorization[];

    /**
    Reads `http://user:password@host:port`, of which only the host has to be there. A user
    and a password may have `%XX` in them. The port is 80 if it is left out.
    */
    static HttpResult!Proxy parse(scope const(char)[] text, MemorySource memory = MemorySource.init)
    {
        import std.algorithm.mutation : move;

        Proxy proxy;
        proxy._authorization = SourcedArray!char(memory);
        foreach (i; 0 .. text.length)
            if (i + 3 <= text.length && text[i .. i + 3] == "://")
            {
                if (!equalsIgnoringCase(text[0 .. i], "http"))
                    return callerErr!Proxy("only a proxy that is spoken to over http is supported");
                text = text[i + 3 .. $];
                break;
            }
        size_t end;
        while (end < text.length && text[end] != '/')
            ++end;
        if (end + 1 < text.length)
            return callerErr!Proxy("the URL of a proxy has a path");
        text = text[0 .. end];
        size_t host;
        foreach (i, c; text)
            if (c == '@')
                host = i + 1;
        proxy.origin.port = defaultPort(Scheme.http);
        if (auto wrong = readAuthority(text[host .. $], proxy.origin.host, proxy.origin.port))
            return callerErr!Proxy(wrong);
        if (host == 0)
            return httpOk(move(proxy));

        const userInfo = text[0 .. host - 1];
        size_t colon;
        while (colon < userInfo.length && userInfo[colon] != ':')
            ++colon;
        auto user = SourcedArray!char(memory), password = SourcedArray!char(memory);
        bool fits = true;
        const rest = colon < userInfo.length ? userInfo[colon + 1 .. $] : null;
        if (!decode(userInfo[0 .. colon], user, fits) || !decode(rest, password, fits))
            return callerErr!Proxy("the user of a proxy has a wrong %XX");
        foreach (c; user[])
            if (c == ':')
                return callerErr!Proxy("the user of a proxy has a colon");
        if (!fits || !putBasic(proxy._authorization, user[], password[]))
            return httpErr!Proxy(HttpError(HttpErrorKind.outOfMemory, HttpPhase.request, Processed.no));
        password[][] = 0;
        return httpOk(move(proxy));
    }

    private static bool decode(scope const(char)[] text, ref SourcedArray!char to, ref bool fits)
    {
        static uint digit(char c) => c <= '9' ? c - '0' : (c | 0x20) - 'a' + 10;

        for (size_t i; i < text.length; ++i)
        {
            char c = text[i];
            if (c == '%')
            {
                if (i + 2 >= text.length || !isHexDigit(text[i + 1]) || !isHexDigit(text[i + 2]))
                    return false;
                c = cast(char)(digit(text[i + 1]) << 4 | digit(text[i + 2]));
                i += 2;
            }
            fits &= to.put(c);
        }
        return true;
    }
}

/**
The proxies of a client, and the hosts that are reached without one.

`bypass` is a list with commas, as `no_proxy` has it, in the grammar of Go's package
`httpproxy`: an IP address, a range such as `10.0.0.0/8`, a name, which stands for the names
beneath it too, or `.name` or `*.name` for these alone; each but a range with an optional
port; and `*` for everything. `localhost` and loopback addresses never go through a proxy.
*/
struct ProxyRules
{
    Proxy forHttp;  /// of `http` URLs
    Proxy forHttps; /// of `https` URLs
    private SourcedArray!char _bypass;

@safe pure nothrow @nogc:
    /// Reads two proxies, either of which may be left out, and the list.
    static HttpResult!ProxyRules create(scope const(char)[] forHttp, scope const(char)[] forHttps,
        scope const(char)[] bypass = null, MemorySource memory = MemorySource.init)
    {
        import std.algorithm.mutation : move;

        ProxyRules rules;
        if (forHttp.length)
        {
            auto read = Proxy.parse(forHttp, memory);
            if (read.hasError)
                return httpErr!ProxyRules(read.error);
            rules.forHttp = move(read.value);
        }
        if (forHttps.length)
        {
            auto read = Proxy.parse(forHttps, memory);
            if (read.hasError)
                return httpErr!ProxyRules(read.error);
            rules.forHttps = move(read.value);
        }
        rules._bypass = SourcedArray!char(memory);
        if (!rules._bypass.put(bypass))
            return httpErr!ProxyRules(HttpError(HttpErrorKind.outOfMemory, HttpPhase.request, Processed.no));
        return httpOk(move(rules));
    }

    ///
    bool isSet() const scope => forHttp.isSet || forHttps.isSet;

    /// The proxy for requests to `origin`, or null for the direct way.
    const(Proxy)* choose(in Origin origin) const return @trusted
    {
        auto proxy = origin.scheme == Scheme.https ? &forHttps : &forHttp;
        return proxy.isSet && !isBypassed(origin) ? proxy : null;
    }

    private bool isBypassed(in Origin origin) const scope
    {
        const host = origin.host.text;
        if (host == "localhost")
            return true;
        const ip = origin.host.kind == HostKind.name ? IpBytes.init : IpBytes.read(host);
        if (ip.isLoopback)
            return true;
        auto rest = _bypass[];
        while (rest.length)
        {
            size_t end;
            while (end < rest.length && rest[end] != ',')
                ++end;
            if (matches(trimmed(rest[0 .. end]), host, ip, origin.port))
                return true;
            rest = end < rest.length ? rest[end + 1 .. $] : null;
        }
        return false;
    }

    private static bool matches(scope const(char)[] entry, scope const(char)[] host, in IpBytes ip, ushort port)
    {
        if (entry.length == 0)
            return false;
        if (entry == "*")
            return true;
        foreach (i, c; entry)
            if (c == '/')
            {
                const network = IpBytes.read(entry[0 .. i]);
                size_t bits;
                if (network.isSet && readNumber(entry[i + 1 .. $], network.bits, bits))
                    return ip.isSet && ip.sharesBits(network, bits);
                break; // no range, so it is a name that no host has
            }

        // A port stands behind the only colon, or behind a bracket.
        size_t colons, last;
        foreach (i, c; entry)
            if (c == ':')
            {
                ++colons;
                last = i;
            }
        const bracketed = entry[0] == '[';
        if (colons == 1 && !bracketed || bracketed && last && entry[last - 1] == ']')
        {
            size_t wanted;
            if (last + 1 < entry.length && (!readNumber(entry[last + 1 .. $], ushort.max, wanted) || wanted != port))
                return false;
            entry = entry[0 .. last];
        }
        if (entry.length > 2 && entry[0] == '[' && entry[$ - 1] == ']')
            entry = entry[1 .. $ - 1];
        const other = IpBytes.read(entry);
        if (other.isSet || ip.isSet)
            return other.isSet && ip.sharesBits(other, other.bits);
        if (entry.length > 2 && entry[0 .. 2] == "*.")
            entry = entry[1 .. $];
        if (entry.length == 0)
            return false;
        if (entry[0] != '.')
        {
            if (equalsIgnoringCase(host, entry))
                return true;
            return host.length > entry.length && host[$ - entry.length - 1] == '.'
                && equalsIgnoringCase(host[$ - entry.length .. $], entry);
        }
        return host.length > entry.length && equalsIgnoringCase(host[$ - entry.length .. $], entry);
    }

    private static bool readNumber(scope const(char)[] text, size_t most, out size_t value)
    {
        foreach (c; text)
        {
            if (c < '0' || c > '9')
                return false;
            value = value * 10 + (c - '0');
            if (value > most)
                return false;
        }
        return text.length != 0;
    }
}

@("proxy.Proxy.parse")
@safe pure nothrow @nogc unittest
{
    static void check(string text, string host, ushort port, string authorization = null)
    {
        auto proxy = Proxy.parse(text);
        assert(!proxy.hasError && proxy.value.origin.host.text == host && proxy.value.origin.port == port, text);
        assert(proxy.value.origin.scheme == Scheme.http && proxy.value.authorization == authorization);
    }

    check("http://proxy.test:3128", "proxy.test", 3128);
    check("HTTP://Proxy.test/", "proxy.test", 80);
    check("proxy.test:8080", "proxy.test", 8080);
    check("10.0.0.1", "10.0.0.1", 80);
    check("http://[::1]:8080", "::1", 8080);
    check("http://Aladdin:open%20sesame@p.test", "p.test", 80, "Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==");
    check("me@p.test:1", "p.test", 1, "Basic bWU6");
    check("http://a:b%40c@d@p.test:1", "p.test", 1, "Basic YTpiQGNAZA==");
    static immutable string[9] wrong = ["", "https://p.test", "socks5://p.test:1080", "http://", "http://p.test/x",
        "http://p.test:99999", "http://a%2:b@p.test", "http://a%3Ab:c@p.test", "http://p q.test"];
    foreach (text; wrong)
        assert(Proxy.parse(text).error.kind == HttpErrorKind.invalidRequest, text);
}

/// The cases of Go's `TestUseProxy` and `TestInvalidNoProxy`, and the ones that its
/// documentation describes.
@("proxy.ProxyRules.bypass")
@safe pure nothrow @nogc unittest
{
    import sparkles.http.url : parseUrl;

    static void check(string bypass, string host, bool proxied)
    {
        auto rules = ProxyRules.create("http://p.test:1", "http://s.test:2", bypass);
        char[100] room;
        room[0 .. 7] = "http://";
        room[7 .. 7 + host.length] = host;
        auto url = parseUrl(room[0 .. 7 + host.length]);
        assert(!url.hasError, host);
        assert((rules.value.choose(url.value.origin) !is null) == proxied, host);
    }

    enum list = "foobar.com, .barbaz.net, *.wild.test, 192.168.1.1, 192.168.1.2:81, 192.168.1.3:80, "
        ~ "10.0.0.0/30, 2001:db8::52:0:1, [2001:db8::52:0:2]:443, [2001:db8::52:0:3]:80, 2002:db8:a::45/64";
    check(list, "localhost", false);
    check(list, "127.0.0.1", false);
    check(list, "127.0.0.2", false);
    check(list, "[::1]", false);
    check(list, "[::ffff:127.0.0.1]", false);
    check(list, "[::2]", true);
    check(list, "192.168.1.1", false);
    check(list, "[::ffff:192.168.1.1]", false);
    check(list, "192.168.1.2", true);
    check(list, "192.168.1.3", false);
    check(list, "192.168.1.4", true);
    check(list, "10.0.0.2", false);
    check(list, "10.0.0.4", true);
    check(list, "[2001:db8::52:0:1]", false);
    check(list, "[2001:db8::52:0:2]", true);
    check(list, "[2001:db8::52:0:3]", false);
    check(list, "[2002:db8:a::123]", false);
    check(list, "[fe80::424b:c8be:1643:a1b6]", true);
    check(list, "barbaz.net", true);
    check(list, "www.barbaz.net", false);
    check(list, "foobar.com", false);
    check(list, "www.foobar.com", false);
    check(list, "foofoobar.com", true);
    check(list, "baz.com", true);
    check(list, "localhost.net", true);
    check(list, "local.localhost", true);
    check(list, "barbarbaz.net", true);
    check(list, "wild.test", true);
    check(list, "a.wild.test", false);
    check("*", "a.test", false);
    check("a.test, *", "b.test", false);
    check("", "a.test", true);
    check(" , :1", "a.test", true);
    check("a.test:80", "a.test", false);
    check("a.test:80", "a.test:8080", true);
    check(".A.TEST:81", "b.a.test:81", false);
    check("10.0.0.0/33, 10.0.0.0/x", "10.0.0.0", true);
}

/// Each scheme has its proxy, and one that is not there means the direct way.
@("proxy.ProxyRules.choose")
@safe pure nothrow @nogc unittest
{
    import sparkles.http.url : parseUrl;

    auto plain = parseUrl("http://a.test"), secure = parseUrl("https://a.test");
    auto both = ProxyRules.create("p.test", "s.test");
    assert(both.value.isSet && both.value.choose(plain.value.origin).origin.host.text == "p.test");
    assert(both.value.choose(secure.value.origin).origin.host.text == "s.test");
    auto one = ProxyRules.create(null, "s.test");
    assert(one.value.isSet && one.value.choose(plain.value.origin) is null);
    assert(!ProxyRules().isSet && ProxyRules().choose(plain.value.origin) is null);
    assert(ProxyRules.create("ftp://p.test", null).hasError);
}
