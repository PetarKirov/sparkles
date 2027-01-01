/// Section 3 of `docs/specs/websocket/SPEC.md`.
module handshake_test;

import sparkles.websocket;

@safe:

/// The least that the handshake needs of a head.
private struct Head
{
    string[2][] all_;

    static struct Found { uint count; const(char)[] value; }

    Found get(string name) const scope
    {
        Found found;
        foreach (one; all_)
            if (one[0] == name)
                found = Found(found.count + 1, one[1]);
        return found;
    }

    string[] all(string name) const scope
    {
        string[] values;
        foreach (one; all_)
            if (one[0] == name)
                values ~= one[1];
        return values;
    }
}

private enum good = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";

/// WSH2: an answer that lacks, repeats or changes each field.
@("handshake.checkAnswer")
unittest
{
    const key = WsKey(cast(immutable(ubyte)[16]) "the sample nonce");
    static immutable string[] offered = ["a", "b.2"];
    size_t chosen;
    bool accepts(string[2][] fields, const(char[])[] protocols = null, bool isOptional = false)
    {
        const head = Head(fields);
        const error = checkAnswer(head, key, protocols, isOptional, chosen);
        assert(error.kind == WsErrorKind.none || error.kind == WsErrorKind.badAnswer && error.rule.length);
        return error.kind == WsErrorKind.none;
    }

    enum string[2] accept = ["Sec-WebSocket-Accept", good];
    enum name = "Sec-WebSocket-Protocol";
    assert(accepts([accept]));
    assert(!accepts([]) && !accepts([accept, accept]));
    assert(!accepts([["Sec-WebSocket-Accept", "S3pPLMBiTxaQ9kYGzzhZRbK+xOo="]]));
    assert(!accepts([["Sec-WebSocket-Accept", ""]]));
    assert(!accepts([accept, ["Sec-WebSocket-Extensions", "permessage-deflate"]]));
    assert(!accepts([accept, ["Sec-WebSocket-Extensions", ""]]));

    assert(accepts([accept, [name, "b.2"]], offered) && chosen == 1);
    assert(accepts([accept, [name, "a"]], offered) && chosen == 0);
    foreach (bad; ["", "c", "A", "a, b.2", "a,", "b"])
        assert(!accepts([accept, [name, bad]], offered) && !accepts([accept, [name, bad]], offered, true));
    assert(!accepts([accept, [name, "a"], [name, "a"]], offered));
    assert(!accepts([accept, [name, "a"]]), "nothing was offered");
    assert(!accepts([accept], offered) && accepts([accept], offered, isOptional: true) && chosen == 2);
}

/// WSH3.
@("handshake.checkRequest")
unittest
{
    static uint statusOf(string[2][] fields)
    {
        const head = Head(fields);
        return checkRequest(head).status;
    }

    enum string[2] version_ = ["Sec-WebSocket-Version", "13"];
    enum string[2] key = ["Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="];
    assert(statusOf([version_, key]) == 0);
    assert(statusOf([key]) == 426 && statusOf([version_, version_, key]) == 426);
    foreach (other; ["8", "14", "", "13, 8", "013"])
        assert(statusOf([["Sec-WebSocket-Version", other], key]) == 426);
    assert(statusOf([version_]) == 400 && statusOf([version_, key, key]) == 400);
    foreach (bad; ["", "dGhlIHNhbXBsZSBub25j", "dGhlIHNhbXBsZSBub25jZWE=", "dGhlIHNhbXBsZSBub25jZR==",
            "dGhlIHNhbXBsZSBub25jZQ=", "dGhlIHNhbXBsZSBub25jZ ==", "dGhlIHNhbXBsZSBub25jZQ==\t"])
        assert(statusOf([version_, ["Sec-WebSocket-Key", bad]]) == 400, bad);
    enum name = "Sec-WebSocket-Protocol";
    assert(statusOf([version_, key, [name, "a, b.1 ,c"], [name, "d"]]) == 0);
    foreach (bad; ["a b", "a,,b", "", "a;b"])
        assert(statusOf([version_, key, [name, bad]]) == 400, bad);

    string[] names;
    foreach (one; ProtocolNames("a, b.1\t,c"))
        names ~= one.idup;
    assert(names == ["a", "b.1", "c"]);
    assert(areProtocols(names) && areProtocols(null) && !areProtocols(["a", "a"]) && !areProtocols(["a,b"]));
}

/// WSH4: an origin that differs in scheme, host or port, `null`, and none.
@("handshake.origins")
pure nothrow unittest
{
    static assert(isOriginPolicy!AllowOrigins && isOriginPolicy!AllowSameHost && !isOriginPolicy!int);
    const some = AllowOrigins(["https://example.org", "http://localhost:8080"]);
    assert(some("https://example.org", "x") && some("HTTPS://Example.ORG", "x") && some("http://localhost:8080", "x"));
    assert(some(null, "x") && !AllowOrigins.init("https://example.org", "example.org"));
    foreach (bad; ["http://example.org", "https://example.org:444", "https://a.example.org", "https://example.org.evil",
            "https://example.org/", "null", "", "http://localhost"])
        assert(!some(bad, "example.org"), bad);

    const AllowSameHost same;
    assert(same("https://h", "h") && same("http://h:81", "H:81") && same(null, "h") && same("http://[::1]:1", "[::1]:1"));
    foreach (bad; ["https://h:81", "https://i", "null", "", "h", "ftp://h", "https://", "file://h"])
        assert(!same(bad, "h"), bad);
}
