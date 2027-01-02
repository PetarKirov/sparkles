/// Whole bodies over the system's network, compared byte by byte.
module live_test;

version (unittest)  :

import core.lifetime : move;
import std.algorithm : canFind, countUntil, startsWith;
import std.conv : text, to;
import std.string : split;

import scenario;
import sparkles.event_horizon;
import sparkles.http.client;
import sparkles.test_runner.attributes : slow;
import sparkles.tls.stream : acceptTls;

/// Content whose period fits no buffer, so that a piece in a wrong place shows.
private struct Pattern
{
    enum size_t period = 1_000_003;
    ubyte[] bytes;

    static Pattern make()
    {
        auto p = Pattern(new ubyte[](period));
        uint x = 1;
        foreach (ref b; p.bytes)
        {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            b = cast(ubyte) x;
        }
        return p;
    }

    // At most `n` bytes of the content from `at` on.
    const(ubyte)[] from(ulong at, size_t n) const
    {
        const start = cast(size_t)(at % period);
        return bytes[start .. period - start < n ? period : start + n];
    }
}

// Answers `/<framing>/<length>` until the client ends.
private void serve(S)(ref S stream, in Pattern pattern)
{
    string input;
    for (;;)
    {
        while (!input.canFind("\r\n\r\n"))
        {
            ubyte[4096] room;
            auto n = stream.recvInto(room[]);
            if (n.hasError || n.value == 0)
                return;
            input ~= cast(const(char)[]) room[0 .. n.value];
        }
        const end = input.countUntil("\r\n\r\n") + 4;
        const path = input.split(" ")[1].split("/");
        input = input[end .. $];
        const isChunked = path[1] == "chunked";
        const length = path[2].to!ulong;
        cast(void) stream.sendAll(cast(const(ubyte)[]) text("HTTP/1.1 200 OK\r\n",
            isChunked ? "Transfer-Encoding: chunked" : text("Content-Length: ", length), "\r\n\r\n"));
        for (ulong at; at < length;)
        {
            const left = length - at;
            const piece = pattern.from(at, left < 300_000 ? cast(size_t) left : 300_000);
            static immutable ubyte[2] crlf = ['\r', '\n'];
            const line = isChunked ? text(piece.length.to!string(16), "\r\n") : null;
            if (stream.sendAll(cast(const(ubyte)[]) line, piece, isChunked ? crlf[] : null).hasError)
                return;
            at += piece.length;
        }
        if (isChunked)
            cast(void) stream.sendAll(cast(const(ubyte)[]) "0\r\n\r\n");
    }
}

// Fetches `length` bytes `times` times in each framing.
private void download(ulong length, uint times, bool isSecure)
{
    const pattern = Pattern.make;
    onLoop((ref sched, ref row) {
        auto listener = move(row.cap!"net".listen(ipv4("127.0.0.1", 0)).value);
        const port = listener.localAddress.value.port;
        uint connections;
        together!((ref sc) {
            sc.spawnDaemon(() {
                for (;;)
                {
                    auto stream = listener.accept;
                    if (stream.hasError)
                        return;
                    ++connections;
                    if (!isSecure)
                    {
                        serve(stream.value, pattern);
                        continue;
                    }
                    auto secured = acceptTls(sched, move(stream.value), identity);
                    assert(!secured.hasError);
                    serve(secured.value, pattern);
                    secured.value.close();
                }
            });
            auto done = withHttpClient!((ref client) {
                foreach (i; 0 .. 2 * times)
                {
                    auto got = client.get(text(isSecure ? "https" : "http", "://localhost:", port,
                        i % 2 ? "/chunked/" : "/length/", length));
                    assert(!got.hasError, text(got.error));
                    assert(got.value.timings.isReused == (i != 0));
                    ulong at;
                    for (;;)
                    {
                        auto piece = got.value.read;
                        assert(!piece.hasError, text(at, ": ", piece.error));
                        if (piece.value.length == 0)
                            break;
                        for (auto rest = piece.value; rest.length;)
                        {
                            const wanted = pattern.from(at, rest.length);
                            assert(rest[0 .. wanted.length] == wanted, text("other bytes after ", at));
                            at += wanted.length;
                            rest = rest[wanted.length .. $];
                        }
                    }
                    assert(at == length, text(at));
                }
            })(sched, row, ClientConfig(trust: trust));
            assert(!done.hasError);
        })(sched);
        assert(connections == 1);
    });
}

// The sanitizer keeps hundreds of MiB of freed memory, which is more than a test may take.
version (LDC_AddressSanitizer)
    private enum large = 1 << 26;
else
    private enum large = 1 << 30;

/// HC2, HC5: bodies of every framing on one connection.
@("live.download")
@system unittest
{
    foreach (isSecure; [false, true])
    {
        download(0, 3, isSecure);
        download(1, 3, isSecure);
        download(5_000_000, 2, isSecure);
    }
}

/// ditto, 1 GiB
@("live.download.large")
@slow @system unittest
{
    foreach (isSecure; [false, true])
        download(large, 1, isSecure);
}
