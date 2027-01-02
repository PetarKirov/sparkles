/// The proxies that the user of the system has chosen (HC30 of `docs/specs/http/client.md`).
module sparkles.http.environment;

import sparkles.base.memory_source : MemorySource;
import sparkles.http.errors : HttpResult;
import sparkles.http.proxy : ProxyRules;

/**
Reads `http_proxy`, `https_proxy`, `all_proxy` for what the first two leave open, and
`no_proxy`, each in lower case first. A program hands the result to its client; nothing
reads the environment by itself. Fails for a proxy that this library cannot use.

`HTTP_PROXY` is ignored in a program that a web server started through CGI, because the
field `Proxy` of a request sets that variable there.
*/
HttpResult!ProxyRules proxyFromEnvironment(MemorySource memory = MemorySource.init) @safe nothrow @nogc
{
    version (Windows)
        enum bool namesHaveCase = false;
    else
        enum bool namesHaveCase = true;
    return read(&variable, namesHaveCase, memory);
}

private alias Lookup = const(char)[] delegate(string name) @safe nothrow @nogc;

private const(char)[] variable(string name) @trusted nothrow @nogc
{
    import core.stdc.stdlib : getenv;
    import core.stdc.string : strlen;

    import sparkles.base.text.cstring : toTempStringz;

    const found = getenv(name.toTempStringz.ptr);
    return found is null ? null : found[0 .. strlen(found)];
}

private HttpResult!ProxyRules read(Get)(scope Get get, bool namesHaveCase, MemorySource memory)
{
    const(char)[] either(string lower, string upper)
    {
        auto value = get(lower);
        return value.length ? value : get(upper);
    }

    const isCgi = get("REQUEST_METHOD").length || get("GATEWAY_INTERFACE").length;
    const(char)[] http = isCgi && !namesHaveCase ? null : get("http_proxy");
    if (http.length == 0 && !isCgi)
        http = get("HTTP_PROXY");
    const(char)[] https = either("https_proxy", "HTTPS_PROXY");
    const all = either("all_proxy", "ALL_PROXY");
    return ProxyRules.create(http.length ? http : all, https.length ? https : all,
        either("no_proxy", "NO_PROXY"), memory);
}

/// HC30: which variable counts.
@("environment.proxyFromEnvironment")
@safe nothrow @nogc unittest
{
    static struct Pair
    {
        string name, value;
    }

    static void check(scope const(Pair)[] variables, string http, string https, bool namesHaveCase = true)
    {
        static bool isSame(string a, string b, bool hasCase)
        {
            if (a.length != b.length)
                return false;
            foreach (i, c; a)
                if (c != b[i] && (hasCase || (c ^ b[i]) != 0x20 || (c | 0x20) < 'a' || (c | 0x20) > 'z'))
                    return false;
            return true;
        }

        scope get = (string name) {
            foreach (ref pair; variables)
                if (isSame(pair.name, name, namesHaveCase))
                    return pair.value;
            return null;
        };
        auto made = read(get, namesHaveCase, MemorySource.init);
        assert(!made.hasError);
        assert(made.value.forHttp.origin.host.text == http);
        assert(made.value.forHttps.origin.host.text == https);
    }

    static immutable Pair[] both = [Pair("http_proxy", "a"), Pair("HTTP_PROXY", "b"), Pair("HTTPS_PROXY", "c")];
    check(null, null, null);
    check(both, "a", "c");
    check(both[1 .. $], "b", "c");
    check([Pair("ALL_PROXY", "d"), both[2]], "d", "c");
    check([Pair("ALL_PROXY", "d"), Pair("all_proxy", "e")], "e", "e");
    foreach (sign; ["REQUEST_METHOD", "GATEWAY_INTERFACE"])
    {
        check([Pair(sign, "x"), both[1], both[2]], null, "c");
        check([Pair(sign, "x"), both[0], both[1]], "a", null);
        // Windows cannot tell the two names apart.
        check([Pair(sign, "x"), both[0], both[2]], null, "c", false);
    }
    check([both[0]], "a", null, false);

    scope Lookup socks = (string name) => name == "ALL_PROXY" ? "socks5://a" : null;
    assert(read(socks, true, MemorySource.init).hasError);
}

/// The names reach the system.
@("environment.variable")
@system unittest
{
    import std.process : environment;

    assert(variable("PATH") == environment.get("PATH"));
    assert(variable("SPARKLES_HTTP_NO_SUCH_VARIABLE") is null);
}
