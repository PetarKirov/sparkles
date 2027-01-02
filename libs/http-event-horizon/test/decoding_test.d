/// Coded bodies: section 8 of `docs/specs/http/client.md`.
module decoding_test;

version (unittest)  :

import std.algorithm : canFind;
import std.array : appender, replicate;
import std.conv : text;
import std.zlib : Compress, HeaderFormat;

import scenario;
import sparkles.content_coding : Coding, Decoder, isAvailable;
import sparkles.http;
import sparkles.http.client;
import sparkles.http.decoding : Decoding;

private string gzipped(string content)
{
    auto compress = new Compress(9, HeaderFormat.gzip);
    return cast(string)(compress.compress(content) ~ compress.flush);
}

private Reply coded(string coding, string content, bool isChunked = false)
{
    const field = coding is null ? null : text("Content-Encoding: ", coding, "\r\n");
    if (!isChunked)
        return ok(content, field);
    string chunks;
    foreach (i; 0 .. content.length)
        chunks ~= text("1\r\n", content[i], "\r\n");
    return Reply(text("HTTP/1.1 200 OK\r\n", field, "Transfer-Encoding: chunked\r\n\r\n", chunks, "0\r\nT: 1\r\n\r\n"));
}

private ClientConfig* decoding(ulong maximum = 1 << 20)
{
    auto config = new ClientConfig;
    config.decode!Decoder(maximum);
    return config;
}

/// HX3: asking for it is `@safe nothrow @nogc` like everything else.
private void asked(ref ClientConfig config) @safe pure nothrow @nogc
{
    config.decode!Decoder(1);
}

// What the client makes of `reply`.
private struct Got
{
    string content;
    HttpError error;
    bool isDecoded, isReused;
}

private Got fetch(Reply reply, ClientConfig* config, string method = "GET")
{
    Got result;
    withClient!((ref client, ref world, servers) {
        {
            auto got = client.send(Request("http://h.test/", method));
            assert(!got.hasError, text(got.error));
            result.isDecoded = got.value.isDecoded;
            auto all = appender!string;
            auto read = got.value.readAll(all, ulong.max);
            result.content = all[];
            if (read.hasError)
            {
                result.error = read.error.http;
                assert(got.value.read.error.kind == read.error.kind, "an error stays");
            }
            else
                assert(got.value.read.value.length == 0, "the end stays");
        }
        auto next = client.get("http://h.test/next");
        result.isReused = next.value.timings.isReused;
    })((Asked a) => a.target == "/next" ? ok : reply, config);
    return result;
}

private immutable string plain = "some content that is repeated ".replicate(5000);

/// HC33: nobody is asked for codings, and a body arrives as it was sent.
@("decoding.off")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/");
        assert(!got.value.isDecoded && bodyOf(got.value) == gzipped("x"));
        assert(servers.asked[0].field("Accept-Encoding") is null);
    })((Asked a) => coded("gzip", gzipped("x")));
}

/// HC34: each coding, in both framings; the connection serves again.
@("decoding.codings")
@system unittest
{
    static immutable string br = "\x0f\x02\x80hello\x03";
    static immutable string zstd = "\x28\xb5\x2f\xfd\x00\x58\x29\x00\x00hello";
    foreach (isChunked; [false, true])
    {
        foreach (name; ["gzip", "GZIP", "x-gzip", "identity, gzip", " gzip ,"])
        {
            const got = fetch(coded(name, gzipped(plain), isChunked), decoding);
            assert(got.content == plain && got.isDecoded && got.isReused, text(got.error));
        }
        if (isAvailable(Coding.br))
            assert(fetch(coded("br", br, isChunked), decoding).content == "hello");
        if (isAvailable(Coding.zstd))
            assert(fetch(coded("zstd", zstd, isChunked), decoding).content == "hello");
        foreach (name; [null, "identity"])
        {
            const got = fetch(coded(name, "as it is", isChunked), decoding);
            assert(got.content == "as it is" && !got.isDecoded);
        }
        // Some servers name a coding for a body that has nothing.
        const empty = fetch(coded("gzip", "", isChunked), decoding);
        assert(empty.content == "" && empty.error.kind == HttpErrorKind.none && empty.isReused);
    }
}

/// HC34: what is asked for, and when nothing is decoded.
@("decoding.offer")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        Fields range, own;
        cast(void) range.add("Range", "bytes=0-5");
        cast(void) own.add("accept-encoding", "gzip;q=0.5");
        string[] asked;
        foreach (fields; [null, &range, &own])
            foreach (method; ["GET", "HEAD"])
            {
                auto got = client.send(Request("http://h.test/", method, fields));
                assert(got.value.isDecoded == (fields is null && method == "GET"));
                const content = bodyOf(got.value);
                assert(content == (method == "HEAD" ? "" : fields is null ? "x" : gzipped("x")));
                assert(got.value.fields.get("Content-Encoding").value == "gzip", "the head stays");
                assert(got.value.fields.get("Content-Length").value == text(gzipped("x").length));
            }
        assert(servers.asked[0].field("Accept-Encoding") == Decoder.accepted);
        assert(servers.asked[1].field("Accept-Encoding") == Decoder.accepted);
        foreach (i; 2 .. 4)
            assert(servers.asked[i].field("Accept-Encoding") is null && !servers.asked[i].head.canFind("encoding"));
        foreach (i; 4 .. 6)
            assert(servers.asked[i].field("Accept-Encoding") is null
                && servers.asked[i].field("accept-encoding") == "gzip;q=0.5");
    })((Asked a) {
        auto reply = coded("gzip", gzipped("x"));
        if (a.method == "HEAD")
            reply.bytes = reply.bytes[0 .. $ - gzipped("x").length];
        return reply;
    }, decoding);
}

/// HC34: what is refused. The connection is not used again.
@("decoding.refused")
@system unittest
{
    const whole = gzipped(plain);
    foreach (isChunked; [false, true])
    {
        foreach (name; ["gzip, gzip", "gzip, br", "deflate", "compress", "nonsense", "deflate, gzip"])
        {
            const got = fetch(coded(name, whole, isChunked), decoding);
            assert(got.error.kind == HttpErrorKind.decoding && got.content == "" && got.isDecoded, name);
            assert(!got.isReused);
        }
        const two = Reply(text("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Encoding: gzip\r\n",
            "Content-Length: 1\r\n\r\nx"));
        assert(fetch(two, decoding).error.kind == HttpErrorKind.decoding);
        auto corrupt = whole.dup;
        corrupt[$ / 2] ^= 0x55;
        foreach (content; [whole[0 .. $ - 1], whole ~ "rest", corrupt.idup, "plain"])
        {
            const got = fetch(coded("gzip", content, isChunked), decoding);
            assert(got.error.kind == HttpErrorKind.decoding && got.error.rule.length, text(got.error));
            assert(got.error.phase == HttpPhase.receiveBody && got.error.processed == Processed.yes);
            // A changed byte shows only at the checksum.
            assert(content == corrupt || plain[0 .. got.content.length] == got.content);
        }
    }
}

/// HC35: nothing beyond the maximum is delivered.
@("decoding.maximum")
@system unittest
{
    const bomb = gzipped("\0".replicate(3 << 20));
    assert(bomb.length < 4000);
    foreach (maximum; [1, 100_000, 3 << 20])
    {
        const got = fetch(coded("gzip", bomb), decoding(maximum));
        const fits = maximum == 3 << 20;
        assert(got.content.length <= maximum);
        assert(fits ? got.content.length == maximum && got.isReused
            : got.error.kind == HttpErrorKind.limit && got.error.limit == HttpLimit.decodedBody);
    }
    assert(fetch(coded("gzip", gzipped("")), decoding(0)).error.kind == HttpErrorKind.none);
}

/// A response that the client itself has done with is not looked at: a redirect, and one
/// that is dropped.
@("decoding.unread")
@system unittest
{
    auto config = decoding;
    config.followRedirects = 1;
    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/");
        assert(bodyOf(got.value) == "x" && servers.connections == 1);
        destroy(got);
        cast(void) client.get("http://h.test/new").value.status;
        assert(client.get("http://h.test/new").value.timings.isReused);
    })((Asked a) => a.target == "/new" ? coded("gzip", gzipped("x"))
        : Reply("HTTP/1.1 302 X\r\nLocation: /new\r\nContent-Encoding: nonsense\r\nContent-Length: 1\r\n\r\nx"),
        config);
}

/// HX11: without memory for a decoder the error says so, and nothing is lost.
@("decoding.noMemory")
@system unittest
{
    import sparkles.base.memory_source : CountingSource;

    static CountingSource counted;
    size_t refusals;
    for (size_t from; ; ++from)
    {
        counted = CountingSource.init;
        auto config = decoding;
        config.memory = counted.source;
        bool isWhole;
        withClient!((ref client, ref world, servers) {
            auto got = client.get("http://h.test/");
            counted.requests = 0;
            counted.refuseFrom = from;
            auto all = appender!string;
            auto read = got.value.readAll(all, ulong.max);
            isWhole = !read.hasError;
            assert(isWhole ? all[] == plain : read.error.kind == HttpErrorKind.outOfMemory, text(from));
        })((Asked a) => coded("gzip", gzipped(plain)), config);
        assert(counted.blocks == 0);
        if (isWhole)
            break;
        assert(++refusals < 50);
    }
    assert(refusals >= 3);
}
