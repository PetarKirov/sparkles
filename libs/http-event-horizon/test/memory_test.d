/// What a server can make the client hold: HX13 of `docs/specs/http/SPEC.md`.
module memory_test;

version (unittest)  :

import core.memory : pureFree, pureMalloc;
import std.array : join, replicate;
import std.conv : text;
import std.range : iota;
import std.algorithm : map, max;

import scenario;
import sparkles.base.memory_source : MemorySource;
import sparkles.http;
import sparkles.http.client;
import sparkles.http.connection_memory : maxConnectionMemory;

/// Counts the bytes that are out, and the most there ever were.
private struct Bytes
{
    size_t now, most;

    MemorySource source() return @trusted => MemorySource(&resize, &this);

    private static void* resize(void* context, void* block, size_t size) @system pure nothrow @nogc
    {
        import core.stdc.string : memcpy;

        auto self = cast(Bytes*) context;
        size_t* made;
        if (size != 0)
        {
            made = cast(size_t*) pureMalloc(size + 16);
            assert(made !is null);
            *made = size;
            self.now += size;
            self.most = max(self.most, self.now);
        }
        if (block !is null)
        {
            auto old = cast(size_t*)(cast(ubyte*) block - 16);
            if (size != 0)
                memcpy(cast(ubyte*) made + 16, block, *old < size ? *old : size);
            self.now -= *old;
            pureFree(old);
        }
        return made is null ? null : cast(ubyte*) made + 16;
    }
}

// Runs requests against `answer` and returns the most memory that was out.
private size_t measure(ClientLimits limits, Reply delegate(Asked) answer, bool succeeds = true)
{
    static Bytes bytes;
    bytes = Bytes.init;
    limits.connections = limits.connectionsPerOrigin = 1;
    ClientConfig config = {memory: bytes.source, limits: limits, followRedirects: mostRedirects};
    withClient!((ref client, ref world, servers) {
        foreach (_; 0 .. 3)
        {
            auto got = client.get("http://h.test/");
            if (got.hasError)
            {
                assert(!succeeds, text(got.error));
                continue;
            }
            for (;;)
            {
                auto piece = got.value.read;
                assert(succeeds != piece.hasError || !succeeds, text(piece.error));
                if (piece.hasError || piece.value.length == 0)
                    break;
            }
        }
    })(answer, &config);
    assert(bytes.now == 0);
    return bytes.most;
}

// Whether the head in `bytes` is as large as the limits allow.
private string filled(string start, string name, uint bytes, uint fields, string end = "\r\n")
{
    // HL1 counts 32 bytes more for each field.
    const left = bytes - start.length - end.length - 32 * fields - fields * (name.length + 4);
    string all = start;
    foreach (i; 0 .. fields)
        all ~= text(name, ": ", "v".replicate(left / fields + (i < left % fields)), "\r\n");
    return all ~ end;
}

/// The largest legal messages and some that are too large stay within the bound, and
/// come near it.
@("memory.bound")
@system unittest
{
    ClientLimits small = {headBytes: 4096, headFields: 20, trailerBytes: 700, trailerFields: 9, receiveBuffer: 3000};
    foreach (limits; [ClientLimits.init, small])
    {
        const bound = maxConnectionMemory(limits), head = limits.headBytes;
        size_t most;

        void check(string name, size_t got, int line = __LINE__)
        {
            assert(got <= bound, text(name, ": ", got, " of ", bound));
            most = max(most, got);
        }

        const trailers = filled("", "T", limits.trailerBytes, limits.trailerFields);
        const body_ = "800\r\n" ~ "b".replicate(2048) ~ "\r\n";
        const chunked = filled("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n", "F", head - 64,
            limits.headFields - 1) ~ body_.replicate(40) ~ "0\r\n" ~ trailers;
        check("fields", measure(limits, (Asked a) => Reply(chunked)));
        check("one field", measure(limits, (Asked a) => Reply(filled("HTTP/1.1 200 X\r\n", "F", head, 1), ends: true)));
        const interim = filled("HTTP/1.1 103 X\r\n", "F", head / 10, 3);
        check("interim", measure(limits, (Asked a) => Reply(interim.replicate(8) ~ okay)));

        // Every redirect is relative to one that is as long as it can be.
        string location(size_t length, size_t n) => text("/", n, "/", "p".replicate(length - 3));
        Reply redirect(Asked a)
        {
            if (a.nth % 3 == 0)
                return Reply(chunked);
            const fixed = "HTTP/1.1 307 X\r\nLocation: \r\n\r\n".length + 32 + 64;
            const path = a.nth % 3 == 1 ? location(head - 200, a.nth) : "?" ~ "q".replicate(head - fixed - 200);
            return Reply(text("HTTP/1.1 307 X\r\nContent-Length: 0\r\nLocation: ", path, "\r\n\r\n"));
        }

        check("redirects", measure(limits, &redirect, false));
        // HL27
        check("many redirects", measure(limits, (Asked a) => a.nth % (mostRedirects + 1) == 0 ? Reply(chunked)
            : Reply(text("HTTP/1.1 307 X\r\nContent-Length: 0\r\nLocation: ", location(head - 200, a.nth), "\r\n\r\n"))));
        check("too large", measure(limits, (Asked a) => Reply("HTTP/1.1 200 X\r\nA: " ~ "v".replicate(2 * head)), false));
        check("too many", measure(limits, (Asked a) => Reply("HTTP/1.1 200 X\r\n" ~ "A:b\r\n".replicate(2000)), false));
        check("no end", measure(limits, (Asked a) => Reply("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n"
            ~ "0".replicate(4000) ~ trailers.replicate(3)), false));
        assert(most >= bound / 2, text(most, " of ", bound));
    }
}
