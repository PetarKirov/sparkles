/**
What has to hold for every input (oracle O6 of `docs/specs/http/testing.md`). The
tests here try mutated vectors; `libs/http/fuzz/fuzz.d` runs the same functions
under libFuzzer.
*/
module fuzz_targets;

import std.algorithm.iteration : splitter;
import std.algorithm.searching : startsWith;
import std.string : lineSplitter;

import sparkles.http;
import transcript;

@safe:

/// The functions, by the name that the fuzzer's program takes.
alias Target = void function(scope const(ubyte)[] input) @safe;
/// ditto
static immutable string[] targetNames = ["request", "response", "upgrade", "url"];
/// ditto
immutable Target[] targets = [&checkRequest, &checkResponse, &checkUpgrade, &checkUrl];

/// The engine of a server gives the same events for every splitting, and what it
/// accepts is well formed.
void checkRequest(scope const(ubyte)[] input)
{
    check!(Role.server)(input, Asked.init);
}

/// ditto, of a client; the first byte picks the request that is answered.
void checkResponse(scope const(ubyte)[] input)
{
    if (input.length == 0)
        return;
    static immutable string[3] methods = ["GET", "HEAD", "CONNECT"];
    check!(Role.client)(input[1 .. $], Asked(methods[input[0] < 0x20 ? input[0] % 3 : 0]));
}

/// ditto, after an offer.
void checkUpgrade(scope const(ubyte)[] input)
{
    check!(Role.client)(input, Asked("GET", "websocket"));
}

private void check(Role role)(scope const(ubyte)[] input, Asked asked)
{
    size_t hash = 17;
    foreach (b; input)
        hash = hash * 31 + b;
    const whole = transcriptOf!role(input, Cuts.init, asked);
    assert(transcriptOf!role(input, Cuts(every: 1), asked) == whole);
    assert(transcriptOf!role(input, Cuts(every: 2 + hash % 13), asked) == whole);
    if (input.length)
        assert(transcriptOf!role(input, Cuts(at: hash / 13 % input.length), asked) == whole);

    auto engine = Http1!role(Http1!role.Limits.init);
    static if (role == Role.client)
    {
        Fields none;
        cast(void) engine.request(RequestLine(asked.method, asked.method == "CONNECT" ? null : "/",
            asked.method == "CONNECT" ? TargetForm.tunnel : TargetForm.path, upgrade: asked.upgrade),
            parseUrl("http://h/").value.origin, BodySize.none, none);
        flush(engine);
    }
    for (;;)
    {
        const got = engine.receive(input);
        assert(got.consumed <= input.length && got.data.length <= got.consumed);
        input = input[got.consumed .. $];
        if (got.event == Http1Event.needInput)
        {
            assert(input.length == 0);
            return;
        }
        if (got.event == Http1Event.data)
            assert(got.data.length != 0);
        if (got.event >= Http1Event.paused)
            break;
        checkFields(engine.fields);
        checkFields(engine.trailers);
        static if (role == Role.server)
        {
            foreach (c; engine.target)
                assert(c > ' ' && c < 0x7f && c != '#');
            assert(isToken(engine.method));
            assert(engine.isHttp11 ? engine.host.kind != HostKind.none : true);
            if (got.event == Http1Event.end)
            {
                Fields none;
                assert(!engine.respond(200, BodySize.none, none).hasError);
                flush(engine);
            }
        }
    }
    // HX9: nothing changes an end.
    if (engine.theirs == SideState.failed)
    {
        flush(engine);
        assert(engine.receive(input).event == Http1Event.failed && !engine.hasPending);
    }
}

private void checkFields(ref const Fields fields)
{
    foreach (i; 0 .. fields.length)
    {
        assert(isToken(fields[i].name));
        assert(isFieldValue(fields[i].value));
        foreach (c; fields[i].value)
            assert(c != '\r' && c != '\n' && c != '\0');
    }
}

/// What a URL becomes parses to itself, and has nothing that a request cannot
/// carry. A zero byte separates a base from a reference.
void checkUrl(scope const(ubyte)[] input)
{
    auto written = cast(const(char)[]) input;
    size_t zero;
    while (zero < written.length && written[zero] != '\0')
        ++zero;
    auto url = parseUrl(written[0 .. zero]);
    if (url.hasError)
        return;
    checkCanonical(url.value);
    if (zero == written.length)
        return;
    auto next = resolveReference(url.value, written[zero + 1 .. $]);
    if (!next.hasError)
        checkCanonical(next.value);
}

private void checkCanonical(ref const Url url)
{
    Origin.AuthorityText room;
    const all = nameOf(url.origin.scheme) ~ "://" ~ url.origin.authority(room) ~ url.target;
    foreach (c; all)
        assert(c > ' ' && c < 0x7f && c != '#' && c != '\\');
    auto again = parseUrl(all);
    assert(!again.hasError && again.value.origin == url.origin && again.value.target == url.target);
    assert(url.path[0] == '/');
}

/// The vectors that a target begins with.
immutable(ubyte)[][] seedsOf(size_t target)
{
    immutable(ubyte)[][] all;
    if (target == 3)
    {
        static immutable file = import("urls.txt");
        foreach (block; file.splitter("\n\n"))
        {
            string url, base;
            foreach (line; block.lineSplitter)
                if (line.startsWith("url    "))
                    url = unescaped(line[7 .. $]);
                else if (line.startsWith("base   "))
                    base = unescaped(line[7 .. $]);
            all ~= cast(immutable(ubyte)[])(base.length ? base ~ "\0" ~ url : url);
        }
        return all;
    }
    static immutable string[2] files = [import("llhttp.txt"), import("http-desync-guardian.txt")];
    foreach (file; files)
    {
        bool isServer;
        foreach (line; file.lineSplitter)
            if (line.startsWith("role   "))
                isServer = line[7 .. $] == "server";
            else if (line.startsWith("bytes  ") && isServer == (target == 0))
                all ~= cast(immutable(ubyte)[])((target == 1 ? "\0" : "") ~ unescaped(line[7 .. $]));
    }
    if (target == 2)
        all ~= cast(immutable(ubyte)[]) "HTTP/1.1 101 \r\nConnection: upgrade\r\nUpgrade: websocket\r\n\r\n\x81\x00";
    return all;
}

/// Changes vectors at random until the time is over.
private void mutate(uint seed, uint rounds)
{
    import core.memory : GC;
    import std.random : Mt19937, uniform;

    static immutable string[] pieces = [
        "\r\n", "\n", "\r", "\0", " ", "\t", ":", ",", ";", "0", "1", "ffffffffffffffff", "9223372036854775807",
        "HTTP/1.1", "HTTP/1.0", "chunked", "Transfer-Encoding: ", "Content-Length: ", "Connection: close\r\n",
        "Connection: upgrade\r\n", "Upgrade: websocket\r\n", "Host: a\r\n", "\r\n\r\n", "0\r\n\r\n", "//", "/../",
        "[::1]", "%2e", "@", "?", "#", "\x80", "\x7f",
    ];
    auto random = Mt19937(seed);
    foreach (i, target; targets)
    {
        const seeds = seedsOf(i);
        foreach (round; 0 .. rounds)
        {
            auto input = seeds[uniform(0, seeds.length, random)].dup;
            foreach (_; 0 .. uniform(1, 5, random))
            {
                const at = uniform(0, input.length + 1, random);
                const end = uniform(at, (at + 12 < input.length ? at + 12 : input.length) + 1, random);
                switch (uniform(0, 5, random))
                {
                    case 0:
                        input = input[0 .. at] ~ input[end .. $];
                        break;
                    case 1:
                        input = input[0 .. at] ~ cast(const(ubyte)[]) pieces[uniform(0, pieces.length, random)] ~ input[at .. $];
                        break;
                    case 2:
                        input = input[0 .. end] ~ input[at .. $];
                        break;
                    case 3:
                        const other = seeds[uniform(0, seeds.length, random)];
                        input = input[0 .. at] ~ other[uniform(0, other.length + 1, random) .. $];
                        break;
                    default:
                        if (at < input.length)
                            input[at] = uniform!ubyte(random);
                }
            }
            target(input);
            if (round % 1024 == 0) // the limit of a test's memory is low
                GC.collect();
        }
    }
}

/// HX8 to HX10 on mutated vectors.
@("http1.fuzz.short")
unittest
{
    mutate(1, 2_000);
}

version (unittest)
{
    import sparkles.test_runner.attributes : slow;

    /// ditto, for about a quarter of a minute, with other inputs on every day.
    @slow @("http1.fuzz.long")
    unittest
    {
        import std.datetime.systime : Clock;

        const day = cast(uint)(Clock.currTime.toUnixTime / 86_400);
        foreach (round; 0 .. 60)
            mutate(day * 60 + round, 10_000);
    }
}
