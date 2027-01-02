/// Following redirects: what the status, the method and the target decide
/// (section 6 of `docs/specs/http/client.md`).
module sparkles.http.redirect;

import sparkles.http.errors : HttpErrorKind;
import sparkles.http.fields : Fields;
import sparkles.http.syntax : equalsIgnoringCase;
import sparkles.http.url : resolveReference, Scheme, Url;
import sparkles.base.memory_source : MemorySource;

/// Why a client that follows redirects returned one (HC27).
enum RedirectStop : ubyte
{
    none,        /// the response is no redirect, or the client was not asked to follow
    tooMany,     /// it has followed as many as it may
    badLocation, /// `Location` is missing, is there twice, or is no URL that this library takes
    leavesHttps, /// it leads from `https` to `http`
    sameAgain,   /// the same method would be sent to the same URL a second time
    bodyIsGone,  /// the body would have to be sent again, and its source cannot rewind
    noMemory,    /// there was none to go on
}

/// Whether a status sends the client to the URL in `Location`.
bool isRedirect(uint status) @safe pure nothrow @nogc
    => status == 301 || status == 302 || status == 303 || status == 307 || status == 308;

/// Whether the next request is a `GET` without a body, instead of the same again.
bool becomesGet(uint status, scope const(char)[] method) @safe pure nothrow @nogc
    => status == 303 ? method != "HEAD" : (status == 301 || status == 302) && method == "POST";

/// Whether a field describes the body, and has no meaning without one.
bool describesBody(scope const(char)[] name) @safe pure nothrow @nogc
    => name.length > 8 && equalsIgnoringCase(name[0 .. 8], "Content-");

/**
Finds where a redirect leads.

Params:
    base = the URL of the request that was answered
    fields = of the answer
    target = the URL to go to, if the result is `RedirectStop.none`
    memory = for the new URL
*/
RedirectStop redirectTarget(ref const Url base, ref const Fields fields, ref Url target,
    MemorySource memory = MemorySource.init) @safe pure nothrow @nogc
{
    import std.algorithm.mutation : move;

    const location = fields.get("Location");
    if (!location.isSingle)
        return RedirectStop.badLocation;
    auto found = resolveReference(base, location.value, memory);
    if (found.hasError)
        return found.error.kind == HttpErrorKind.outOfMemory ? RedirectStop.noMemory : RedirectStop.badLocation;
    if (base.origin.scheme == Scheme.https && found.value.origin.scheme == Scheme.http)
        return RedirectStop.leavesHttps;
    target = move(found.value);
    return RedirectStop.none;
}

/// HC27: every status and method.
@("redirect.becomesGet")
@safe pure nothrow @nogc unittest
{
    static immutable string[7] methods = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "FROB"];
    foreach (uint status; 300 .. 400)
        foreach (method; methods)
        {
            const gets = status == 303 && method != "HEAD" || (status == 301 || status == 302) && method == "POST";
            assert(becomesGet(status, method) == gets);
        }
    assert(!isRedirect(300) && !isRedirect(304) && !isRedirect(305) && isRedirect(301) && isRedirect(308));
    assert(describesBody("content-TYPE") && describesBody("Content-Encoding"));
    assert(!describesBody("Content") && !describesBody("Accept"));
}

@("redirect.redirectTarget")
@safe pure nothrow @nogc unittest
{
    import sparkles.http.url : Origin, parseUrl;

    static RedirectStop go(string from, scope const(string)[] locations, string to = null)
    {
        auto base = parseUrl(from);
        Fields fields;
        foreach (location; locations)
            cast(void) fields.add("Location", location);
        Url target;
        const stop = redirectTarget(base.value, fields, target);
        if (stop == RedirectStop.none)
        {
            auto wanted = parseUrl(to);
            assert(target.origin == wanted.value.origin && target.target == wanted.value.target, target.target);
        }
        return stop;
    }

    static immutable string[1][6] one = [["/b?c#d"], ["//Other.test:81"], ["?q"], ["http://a.test/"],
        ["https://a.test/"], ["http://u:p@a.test/"]];
    assert(go("http://a.test/x/y?z", one[0], "http://a.test/b?c") == RedirectStop.none);
    assert(go("http://a.test/x/y?z", one[1], "http://other.test:81/") == RedirectStop.none);
    assert(go("http://a.test/x/y?z", one[2], "http://a.test/x/y?q") == RedirectStop.none);
    assert(go("https://a.test/", one[3]) == RedirectStop.leavesHttps);
    assert(go("http://a.test/", one[4], "https://a.test/") == RedirectStop.none);
    assert(go("http://a.test/", one[5]) == RedirectStop.badLocation);
    static immutable string[2] two = ["/a", "/b"];
    assert(go("http://a.test/", two) == RedirectStop.badLocation);
    assert(go("http://a.test/", null) == RedirectStop.badLocation);
}
