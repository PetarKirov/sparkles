/// URLs, hosts, origins and references (HU1 to HU6 of
/// `docs/specs/http/messages.md`).
module url_test;

import std.algorithm.iteration : splitter;
import std.algorithm.searching : startsWith;
import std.conv : text;
import std.string : lineSplitter;

import sparkles.http;
import transcript : escaped, unescaped;

@safe:

private string written(ref const Url url) pure
{
    Origin.AuthorityText room;
    return text(nameOf(url.origin.scheme), "://", url.origin.authority(room), url.target);
}

/// The URL in its canonical form, or why there is none.
private string read(scope const(char)[] url, scope const(char)[] base = null) pure
{
    auto parsed = parseUrl(base is null ? url : base);
    if (!parsed.hasError && base !is null)
    {
        auto resolved = resolveReference(parsed.value, url);
        return resolved.hasError ? "refused: " ~ resolved.error.rule : written(resolved.value);
    }
    return parsed.hasError ? "refused: " ~ parsed.error.rule : written(parsed.value);
}

/// HU1 to HU5 on the cases of the web platform.
@("url.vectors")
unittest
{
    static immutable file = import("urls.txt");
    string wrong;
    size_t n, equal;
    foreach (block; file.splitter("\n\n"))
    {
        string[string] parts;
        foreach (line; block.lineSplitter)
            foreach (name; ["url", "base", "theirs", "ours", "why"])
                if (line.startsWith(name ~ " "))
                    parts[name] = line[name.length .. $].stripped;
        if ("theirs" !in parts)
            continue;
        ++n;
        const base = parts.get("base", null);
        const got = escaped(read(unescaped(parts.get("url", "")), base is null ? null : unescaped(base)));
        const same = got == parts["theirs"];
        equal += same;
        const refused = got.startsWith("refused: ");
        const explained = "why" in parts || refused;
        if (got != parts.get("ours", parts["theirs"]) || !same && !explained)
            wrong ~= text("url    ", parts.get("url", ""), "\n", base is null ? "" : "base   " ~ base ~ "\n",
                "theirs ", parts["theirs"], "\nours   ", got, "\n\n");
    }
    assert(wrong.length == 0, wrong);
    assert(n > 300 && equal > 100);
}

private string stripped(string line) pure
{
    while (line.startsWith(" "))
        line = line[1 .. $];
    return line;
}

/// HU5: the examples of RFC 3986 §5.4.
@("url.resolveReference.rfc3986")
pure unittest
{
    enum b = "http://a/b/c/d;p?q";
    static immutable string[2][] normal = [
        ["g", "/b/c/g"], ["./g", "/b/c/g"], ["g/", "/b/c/g/"], ["/g", "/g"], ["?y", "/b/c/d;p?y"],
        ["g?y", "/b/c/g?y"], ["#s", "/b/c/d;p?q"], ["g#s", "/b/c/g"], ["g?y#s", "/b/c/g?y"], [";x", "/b/c/;x"],
        ["g;x", "/b/c/g;x"], ["g;x?y#s", "/b/c/g;x?y"], ["", "/b/c/d;p?q"], [".", "/b/c/"], ["./", "/b/c/"],
        ["..", "/b/"], ["../", "/b/"], ["../g", "/b/g"], ["../..", "/"], ["../../", "/"], ["../../g", "/g"],
        // Abnormal ones.
        ["../../../g", "/g"], ["../../../../g", "/g"], ["/./g", "/g"], ["/../g", "/g"], ["g.", "/b/c/g."],
        [".g", "/b/c/.g"], ["g..", "/b/c/g.."], ["..g", "/b/c/..g"], ["./../g", "/b/g"], ["./g/.", "/b/c/g/"],
        ["g/./h", "/b/c/g/h"], ["g/../h", "/b/c/h"], ["g;x=1/./y", "/b/c/g;x=1/y"], ["g;x=1/../y", "/b/c/y"],
        ["g?y/./x", "/b/c/g?y/./x"], ["g?y/../x", "/b/c/g?y/../x"], ["g#s/../x", "/b/c/g"],
    ];
    foreach (one; normal)
        assert(read(one[0], b) == "http://a" ~ one[1], one[0]);
    assert(read("//g", b) == "http://g/");
    assert(read("https://g/?x", b) == "https://g/?x");
    foreach (other; ["g:h", "http:g", "javascript:x", "ftp://a/"])
        assert(read(other, b).startsWith("refused"));
    // The port and the brackets of the base are kept.
    assert(read("/x", "https://[::1]:8443/") == "https://[::1]:8443/x");
}

/// HU2, HU3: hosts in every spelling, and the one they become.
@("url.hosts")
pure unittest
{
    import std.array : replicate;

    static string of(string host) pure
    {
        const got = read("http://" ~ host ~ "/");
        return got.startsWith("refused") ? null : got[7 .. $ - 1];
    }

    static immutable string[2][] good = [
        ["EXAMPLE.org", "example.org"], ["example.org.", "example.org."], ["a_b-c.d1", "a_b-c.d1"],
        ["xn--mnchen-3ya.de", "xn--mnchen-3ya.de"], ["1.2.3.4", "1.2.3.4"], ["0.0.0.0", "0.0.0.0"],
        ["255.255.255.255", "255.255.255.255"], ["1a", "1a"], ["1.a", "1.a"], ["0xg.a", "0xg.a"],
        ["[::]", "[::]"], ["[::1]", "[::1]"], ["[1::]", "[1::]"], ["[0:0:0:0:0:0:0:1]", "[::1]"],
        ["[2001:DB8:0:0:1:0:0:1]", "[2001:db8::1:0:0:1]"], ["[2001:db8:0:1:1:1:1:1]", "[2001:db8:0:1:1:1:1:1]"],
        ["[1:0:0:2:0:0:0:3]", "[1:0:0:2::3]"], ["[::ffff:1.2.3.4]", "[::ffff:102:304]"],
        ["[1:2:3:4:5:6:1.2.3.4]", "[1:2:3:4:5:6:102:304]"], ["[0001:0020:0300:4000::]", "[1:20:300:4000::]"],
        ["h:80", "h"], ["h:443", "h:443"], ["h:", "h"], ["h:0080", "h"], ["h:65535", "h:65535"],
    ];
    foreach (one; good)
        assert(of(one[0]) == one[1], one[0]);
    foreach (bad; ["", ".", "a..b", ".a", "a b", "a%62", "\xc3\xa4", "1.2.3", "1.2.3.4.5", "1.2.3.256", "01.2.3.4",
            "1.2.3.04", "127.1", "2130706433", "0x7f.1", "a.0x7f", "a.1", "1.2.3.4.", "a.1.", "[", "[]", "[:]", "[:::]",
            "[1]", "[1:2:3:4:5:6:7]", "[1:2:3:4:5:6:7:8:9]", "[1::2::3]", "[1:2:3:4:5:6:7::8]", "[12345::]", "[g::]",
            "[::1", "[::1%25eth0]", "[::1.2.3]", "[::1.2.3.4:1]", "[1:2:3:4:5:6:7:1.2.3.4]", "[1:]", "[:1]", "h:0",
            "h:65536", "h:99999999999999999999", "h:-1", "h:+1", "h:1:2", "u@h", "u:p@h", "@h", "a\\b", "a\0b"])
        assert(of(bad) is null, bad);

    const label = "a".replicate(63);
    const long253 = text(label, ".", label, ".", label, ".", "a".replicate(61));
    assert(of(label) == label && of("a" ~ label) is null);
    assert(long253.length == 253 && of(long253) == long253 && of(long253 ~ ".") == long253 ~ ".");
    assert(of(long253[0 .. $ - 1] ~ "aa") is null && of(long253[0 .. $ - 1] ~ "aa.") is null);
}

/// HU1: every byte in a path, a query and a fragment.
@("url.everyByte")
pure unittest
{
    foreach (uint n; 0 .. 256)
    {
        const c = cast(char) n;
        const isWord = n < 0x80 && (c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9');
        bool plain = isWord;
        foreach (other; "-._~!$&'()*+,;=:@/")
            plain |= c == other;
        static bool isGood(string url) pure => !parseUrl(url).hasError;
        assert(isGood("http://h/a" ~ c ~ "b") == (plain || c == '?' || c == '#'));
        assert(isGood("http://h/?a" ~ c ~ "b") == (plain || c == '?' || c == '#' || c == '[' || c == ']'));
        assert(isGood("http://h/#a" ~ c ~ "b") == (plain || c == '?'));
    }
    foreach (bad; ["%", "%4", "%4g", "%g4", "a%", "a%4"])
        foreach (before; ["http://h/", "http://h/?", "http://h/#"])
            assert(parseUrl(before ~ bad).hasError);
    assert(read("http://h/%2F%2e%2E/?%00") == "http://h/%2F%2e%2E/?%00", "what is encoded stays so");
}

/// HU6: whatever the parts hold, the URL has the same structure.
@("url.buildUrl")
pure unittest
{
    const origin = parseUrl("https://h:1/").value.origin;
    auto every = new char[](256);
    foreach (i, ref c; every)
        c = cast(char) i;
    const(char)[][] segments = [every[], "", "a/b", "...", "?", "#", "%2e"];
    const(char)[][] query = ["a&b", "c=d", every[], "", "", "#"];
    auto built = buildUrl(origin, segments, query);
    assert(!built.hasError);
    const all = written(built.value);
    assert(read(all) == all, "parsing changes nothing");

    size_t i;
    foreach (segment; built.value.path[1 .. $].splitter('/'))
        assert(decoded(segment) == segments[i++]);
    assert(i == segments.length);
    i = 0;
    foreach (pair; built.value.query.splitter('&'))
        foreach (part; pair.splitter('='))
            assert(decoded(part) == query[i++]);
    assert(i == query.length);

    foreach (bad; [".", ".."])
        assert(buildUrl(origin, ["a", bad]).error.kind == HttpErrorKind.invalidRequest);
    assert(buildUrl(Origin.init, ["a"]).hasError);
    assert(buildUrl(origin, null).value.target == "/");
}

private string decoded(scope const(char)[] part) pure
{
    import std.conv : to;

    string all;
    for (size_t i; i < part.length; ++i)
        if (part[i] == '%')
        {
            all ~= cast(char) part[i + 1 .. i + 3].to!ubyte(16);
            i += 2;
        }
        else
            all ~= part[i];
    return all;
}

/// HX11: without memory, parsing fails and keeps nothing.
@("url.noMemory")
@trusted pure nothrow @nogc unittest
{
    import sparkles.base.memory_source : CountingSource;

    foreach (from; 0 .. 4)
    {
        CountingSource counted;
        counted.refuseFrom = from;
        {
            auto url = parseUrl("http://h/a/b?c", counted.source);
            if (url.hasError)
                assert(url.error.kind == HttpErrorKind.outOfMemory);
            else
            {
                auto next = resolveReference(url.value, "../x", counted.source);
                assert(next.hasError ? next.error.kind == HttpErrorKind.outOfMemory : next.value.target == "/x");
            }
        }
        assert(counted.blocks == 0);
    }
}
