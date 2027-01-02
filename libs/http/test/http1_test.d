/// The engine for HTTP/1.1 against the sentences of `docs/specs/http/http1.md`.
module http1_test;

import std.conv : text;

import sparkles.http;
import transcript : flush;

@safe:

private Origin originOf(string url = "http://example.com/") => parseUrl(url).value.origin;

private Fields fieldsOf(string[2][] all...)
{
    Fields fields;
    foreach (one; all)
        assert(!fields.add(one[0], one[1]).hasError);
    return fields;
}

/// What is pending, which then counts as sent.
private string sentBy(E)(ref E engine)
{
    string all;
    while (engine.hasPending)
    {
        foreach (slice; engine.pending[])
            all ~= cast(const(char)[]) slice;
        engine.sent(engine.pending.bytes);
    }
    return all;
}

/// Gives bytes to the engine until it needs more or stops, and lists the events.
/// `rest` gets what it left.
private string give(E)(ref E engine, string bytes, out string rest)
{
    string all;
    auto input = cast(immutable(ubyte)[]) bytes;
    for (;;)
    {
        const got = engine.receive(input);
        input = input[got.consumed .. $];
        if (got.event == Http1Event.needInput)
            break;
        all ~= text(all.length ? " " : "", got.event);
        if (got.event == Http1Event.data)
            all ~= text("[", cast(const(char)[]) got.data, "]");
        if (got.event >= Http1Event.paused)
            break;
    }
    rest = cast(string) input;
    return all;
}

private string give(E)(ref E engine, string bytes)
{
    string rest;
    return give(engine, bytes, rest);
}

private Http1Client client(ClientLimits limits = ClientLimits.init) => Http1Client(limits);
private Http1Server server(ServerLimits limits = ServerLimits.init) => Http1Server(limits);

/// A client that sent this request.
private Http1Client asking(RequestLine line = RequestLine.init, BodySize size = BodySize.none)
{
    auto engine = client;
    Fields none;
    assert(!engine.request(line, originOf, size, none).hasError);
    flush(engine);
    return engine;
}

/// A server that received this.
private Http1Server asked(string request)
{
    auto engine = server;
    cast(void) give(engine, request);
    return engine;
}

/// H1S1 to H1S3: the bytes of requests.
@("http1.request.bytes")
unittest
{
    static string of(RequestLine line, string url, BodySize size, string[2][] fields...)
    {
        auto engine = client;
        const all = fieldsOf(fields);
        auto done = engine.request(line, originOf(url), size, all);
        assert(!done.hasError, done.error.rule);
        return sentBy(engine);
    }

    enum e = "http://example.com/", none = BodySize.none;
    assert(of(RequestLine("GET", "/a?b"), e, none, ["A", "1"], ["a", "2"])
        == "GET /a?b HTTP/1.1\r\nHost: example.com\r\nA: 1\r\na: 2\r\n\r\n");
    // H1S2: three methods say that there is no body.
    foreach (method; ["POST", "PUT", "PATCH"])
        assert(of(RequestLine(method), e, none)
            == method ~ " / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n");
    foreach (method; ["DELETE", "GET", "HEAD", "QUERY"])
        assert(of(RequestLine(method), e, none) == method ~ " / HTTP/1.1\r\nHost: example.com\r\n\r\n");
    assert(of(RequestLine("DELETE"), e, BodySize.of(7))
        == "DELETE / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 7\r\n\r\n");
    assert(of(RequestLine("GET"), e, BodySize.unknown)
        == "GET / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n");
    // H1S3: the port only if it is not the default.
    assert(of(RequestLine(), "https://[::1]:443/", none) == "GET / HTTP/1.1\r\nHost: [::1]\r\n\r\n");
    assert(of(RequestLine(), "https://h:80/", none) == "GET / HTTP/1.1\r\nHost: h:80\r\n\r\n");
    assert(of(RequestLine("GET", "/x", TargetForm.absolute), "http://h:81/", none)
        == "GET http://h:81/x HTTP/1.1\r\nHost: h:81\r\n\r\n");
    assert(of(RequestLine("CONNECT", null, TargetForm.tunnel), "https://h/", none)
        == "CONNECT h:443 HTTP/1.1\r\nHost: h:443\r\n\r\n");
    assert(of(RequestLine("OPTIONS", "*"), e, none) == "OPTIONS * HTTP/1.1\r\nHost: example.com\r\n\r\n");
    assert(of(RequestLine("PUT", "/", expectsContinue: true), e, BodySize.of(1))
        == "PUT / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 1\r\nExpect: 100-continue\r\n\r\n");
    assert(of(RequestLine("GET", "/", closes: true), e, none)
        == "GET / HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n");
    assert(of(RequestLine("GET", "/", upgrade: "websocket"), e, none)
        == "GET / HTTP/1.1\r\nHost: example.com\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n");
}

/// What a caller must not ask for is refused before a byte is written, and the
/// connection stays usable.
@("http1.request.invalid")
unittest
{
    auto engine = client;
    Fields none;
    void refuses(RequestLine line, BodySize size = BodySize.none, Origin origin = originOf)
    {
        assert(engine.request(line, origin, size, none).error.kind == HttpErrorKind.invalidRequest, line.target);
        assert(engine.isIdle && !engine.hasPending);
    }

    refuses(RequestLine(""));
    refuses(RequestLine("GET "));
    refuses(RequestLine("G\r\n"));
    foreach (target; ["", "x", "/ ", "/#", "/\r\nA: 1", "/\x7f", "/\xff", "*", "http://h/"])
        refuses(RequestLine("GET", target));
    refuses(RequestLine("CONNECT"));
    refuses(RequestLine("GET", "/", TargetForm.tunnel));
    refuses(RequestLine("CONNECT", null, TargetForm.tunnel), BodySize.of(0));
    refuses(RequestLine(), BodySize.none, Origin.init);
    // H1U1.
    refuses(RequestLine("POST", "/", upgrade: "a"));
    refuses(RequestLine("GET", "/", upgrade: "a"), BodySize.of(0));
    refuses(RequestLine("GET", "/", TargetForm.absolute, upgrade: "a"));
    foreach (protocol; ["", "a, b", "a b", "a/", "/1", "a\r\n", "a/1/2"])
        refuses(RequestLine("GET", "/", upgrade: protocol));
    assert(!engine.request(RequestLine("GET", "/", upgrade: "a/1"), originOf, BodySize.none, none).hasError);
    refusesBusy(engine);
}

private void refusesBusy(ref Http1Client engine)
{
    Fields none;
    assert(engine.request(RequestLine(), originOf, BodySize.none, none).error.kind == HttpErrorKind.invalidRequest);
}

/// H1S4, H1B: bodies of known and unknown length, and how output is taken away
/// in pieces of every size.
@("http1.send.bodies")
unittest
{
    Fields none;
    foreach (step; 1 .. 90)
    {
        auto engine = client;
        string all;
        void send(size_t atLeast)
        {
            while (engine.hasPending)
            {
                const pending = engine.pending;
                assert(pending.bytes >= atLeast);
                atLeast = 0;
                size_t left = step;
                foreach (slice; pending[])
                {
                    const n = left < slice.length ? left : slice.length;
                    all ~= cast(const(char)[]) slice[0 .. n];
                    left -= n;
                }
                engine.sent(step - left);
            }
        }

        cast(void) engine.request(RequestLine("POST", "/"), originOf, BodySize.unknown, none);
        assert(engine.takesData);
        assert(!engine.sendData(cast(const(ubyte)[]) "hello").hasError);
        assert(engine.sendData(cast(const(ubyte)[]) "x").error.kind == HttpErrorKind.invalidRequest);
        send(70); // H1S4: the head and the first piece
        assert(!engine.sendData(null).hasError, "an empty piece is no last chunk");
        assert(!engine.sendData(cast(const(ubyte)[]) "0123456789abcdef!").hasError);
        assert(!engine.finish.hasError);
        send(1);
        assert(all == "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n"
            ~ "5\r\nhello\r\n11\r\n0123456789abcdef!\r\n0\r\n\r\n");
        assert(engine.ours == SideState.done);
    }
}

/// HM12: a body that is longer or shorter than announced is an error, its surplus
/// is never sent, and the connection is gone.
@("http1.send.wrongLength")
unittest
{
    Fields none;
    foreach (isLonger; [false, true])
    {
        auto engine = client;
        cast(void) engine.request(RequestLine("POST"), originOf, BodySize.of(4), none);
        flush(engine);
        assert(!engine.sendData(cast(const(ubyte)[]) "abc").hasError);
        flush(engine);
        auto failed = isLonger ? engine.sendData(cast(const(ubyte)[]) "de") : engine.finish;
        assert(failed.error.kind == HttpErrorKind.body_);
        assert(!engine.hasPending && engine.ours == SideState.failed && engine.theirs == SideState.failed);

        auto other = asked("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
        assert(!other.respond(200, BodySize.of(4), none).hasError);
        assert(!other.sendData(cast(const(ubyte)[]) "abc").hasError);
        flush(other);
        failed = isLonger ? other.sendData(cast(const(ubyte)[]) "de") : other.finish;
        assert(failed.error.kind == HttpErrorKind.body_ && !other.hasPending && other.ours == SideState.failed);
    }
}

/// H1C2: when a client may use a connection again.
@("http1.reuse.client")
unittest
{
    static bool isReused(string response, RequestLine line = RequestLine.init)
    {
        auto engine = asking(line);
        string rest;
        const events = give(engine, response, rest);
        assert(events[$ - 3 .. $] == "end" || events[$ - 6 .. $] == "closed", events);
        return engine.isIdle && rest.length == 0;
    }

    assert(isReused("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx"));
    assert(isReused("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx\r\n0\r\n\r\n"));
    assert(isReused("HTTP/1.1 204 \r\n\r\n"));
    assert(isReused("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", RequestLine("HEAD")));
    assert(!isReused("HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n"));
    assert(!isReused("HTTP/1.0 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"));
    assert(!isReused("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: a, Close\r\n\r\n"));
    assert(!isReused("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: a\r\nconnection: CLOSE\r\n\r\n"));
    assert(!isReused("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", RequestLine("GET", "/", closes: true)));
    // HM10, step 6.
    assert(!isReused("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"));
    // A byte is left, whatever it is.
    foreach (surplus; ["H", "\r\n", "\n", "\0"])
        assert(!isReused("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" ~ surplus));

    // The end of the connection ends this body, and the exchange is the last.
    auto engine = asking;
    assert(give(engine, "HTTP/1.1 200 OK\r\n\r\nabc") == "head data[abc]");
    assert(engine.transportEnded(inOrder: true) == Http1Event.end);
    assert(engine.ours == SideState.mustClose && engine.theirs == SideState.mustClose);
    // H1B3: but not if it broke.
    engine = asking;
    cast(void) give(engine, "HTTP/1.1 200 OK\r\n\r\nabc");
    assert(engine.transportEnded(inOrder: false) == Http1Event.failed);
    assert(engine.error.kind == HttpErrorKind.truncated && engine.error.processed == Processed.yes);
}

/// H1C2 and H1C3: a server takes requests one after the other.
@("http1.reuse.server")
unittest
{
    Fields none;
    enum one = "POST /1 HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\nab";
    auto engine = server;
    string rest = one ~ "\r\n" ~ one ~ one;
    foreach (i; 0 .. 3)
    {
        assert(give(engine, rest, rest) == (i == 2 ? "head data[ab] end" : "head data[ab] end paused"));
        assert(engine.path == "/1");
        assert(!engine.respond(200, BodySize.none, none).hasError);
        assert(!engine.isIdle, "the answer is not sent");
        assert(sentBy(engine) == "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        assert(engine.isIdle);
    }

    // Each of these makes an answer the last, and it says so.
    static immutable string[2] last = ["GET / HTTP/1.0\r\n\r\n", "GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"];
    foreach (request; last)
    {
        engine = asked(request);
        cast(void) engine.respond(200, BodySize.none, none);
        assert(sentBy(engine) == "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        assert(engine.ours == SideState.mustClose);
    }
    engine = asked("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
    cast(void) engine.respond(200, BodySize.none, none, closes: true);
    flush(engine);
    assert(engine.ours == SideState.mustClose);

    // An answer before the end of the request: the connection waits for it.
    engine = asked("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\na");
    cast(void) engine.respond(200, BodySize.none, none);
    flush(engine);
    assert(!engine.isIdle);
    assert(give(engine, "b") == "data[b] end" && engine.isIdle);

    // A client that ended its direction still gets its answer.
    engine = asked("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
    assert(engine.transportEnded(inOrder: true) == Http1Event.closed);
    assert(!engine.respond(200, BodySize.none, none).hasError);
    flush(engine);
    assert(engine.ours == SideState.mustClose);
}

/// H1C4: nothing may arrive that was not asked for.
@("http1.idleWatch")
unittest
{
    foreach (bytes; ["\r", "\n", "HTTP/1.1 408 Request Timeout\r\n\r\n"])
    {
        auto engine = client;
        string rest;
        assert(give(engine, bytes, rest) == "closed" && rest == bytes);
        refusesBusy(engine);

        // The same between the decision to send and the first byte sent.
        engine = client;
        Fields none;
        cast(void) engine.request(RequestLine(), originOf, BodySize.none, none);
        assert(give(engine, bytes) == "failed" && engine.error.processed == Processed.no);
        assert(!engine.hasPending);

        // What was offered for sending may have arrived, until `sent` says otherwise.
        engine = client;
        cast(void) engine.request(RequestLine(), originOf, BodySize.none, none);
        cast(void) engine.pending;
        assert(engine.processed == Processed.unknown);
        assert(give(engine, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") == "head end");
        engine = client;
        cast(void) engine.request(RequestLine(), originOf, BodySize.none, none);
        cast(void) engine.pending;
        engine.sent(0);
        assert(engine.processed == Processed.no);
    }
    auto engine = client;
    assert(engine.transportEnded(inOrder: true) == Http1Event.closed);
    refusesBusy(engine);
}

/// H1C5: a response that comes before the request was sent.
@("http1.earlyResponse")
unittest
{
    foreach (size; [BodySize.of(6), BodySize.unknown])
    {
        // Sending goes on, and the connection is used again.
        auto engine = asking(RequestLine("POST"), size);
        cast(void) engine.sendData(cast(const(ubyte)[]) "abc");
        flush(engine);
        assert(give(engine, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") == "head end");
        assert(!engine.isBodyStopped && engine.takesData && !engine.isIdle);
        assert(!engine.sendData(cast(const(ubyte)[]) "def").hasError && !engine.finish.hasError);
        flush(engine);
        assert(engine.isIdle);

        // Sending stops, also in the middle of a piece that the system has.
        engine = asking(RequestLine("POST"), size);
        cast(void) engine.sendData(cast(const(ubyte)[]) "abc");
        cast(void) engine.pending;
        assert(give(engine, "HTTP/1.1 413 No\r\nContent-Length: 2\r\n\r\nno") == "head data[no] end");
        assert(engine.isBodyStopped && !engine.hasPending && !engine.takesData);
        engine.sent(2);
        assert(!engine.hasPending && !engine.finish.hasError);
        assert(engine.ours == SideState.mustClose && engine.theirs == SideState.mustClose);
        assert(engine.processed == Processed.yes);
    }
}

/// H1C6.
@("http1.expectContinue.client")
unittest
{
    static Http1Client start() => asking(RequestLine("POST", "/", expectsContinue: true), BodySize.of(1));
    foreach (answer; ["HTTP/1.1 100 \r\n\r\n", "HTTP/1.1 200 \r\nContent-Length: 0\r\n\r\n", null])
    {
        auto engine = start;
        assert(engine.waitsForContinue && !engine.takesData);
        assert(engine.sendData(cast(const(ubyte)[]) "x").hasError);
        if (answer is null)
            engine.stopWaiting;
        else
            cast(void) give(engine, answer);
        assert(!engine.waitsForContinue && engine.takesData);
    }
    // Another interim response is no permission.
    auto engine = start;
    assert(give(engine, "HTTP/1.1 103 \r\nLink: x\r\n\r\n") == "interim" && engine.waitsForContinue);
    assert(engine.fields.get("link").value == "x");
    assert(give(engine, "HTTP/1.1 417 \r\nContent-Length: 0\r\n\r\n") == "head end");
    assert(engine.isBodyStopped && !engine.waitsForContinue && engine.fields.get("Link").isMissing);
    // A request without a body does not ask.
    assert(!asking(RequestLine("POST", "/", expectsContinue: true)).waitsForContinue);
}

/// ditto
@("http1.expectContinue.server")
unittest
{
    Fields none;
    enum rest = "Host: a\r\nExpect: 100-Continue\r\nContent-Length: 1\r\n\r\n";
    auto engine = asked("POST / HTTP/1.1\r\n" ~ rest);
    assert(engine.expectsContinue);
    assert(!engine.interim(100, none).hasError && !engine.expectsContinue);
    assert(sentBy(engine) == "HTTP/1.1 100 Continue\r\n\r\n");
    assert(give(engine, "x") == "data[x] end");
    cast(void) engine.respond(204, BodySize.none, none);
    assert(sentBy(engine) == "HTTP/1.1 204 No Content\r\n\r\n" && engine.isIdle);

    // An answer without asking for the body is the last one.
    engine = asked("POST / HTTP/1.1\r\n" ~ rest);
    cast(void) engine.respond(403, BodySize.none, none);
    assert(sentBy(engine) == "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");

    // HTTP/1.0 gets no interim response, and it is no error to try.
    engine = asked("POST / HTTP/1.0\r\n" ~ rest);
    assert(!engine.expectsContinue && !engine.interim(103, none).hasError && !engine.hasPending);
    foreach (status; [0, 99, 101, 200, 1000])
        assert(engine.interim(status, none).error.kind == HttpErrorKind.invalidRequest);
}

/// H1S5: what has no body, whatever is written.
@("http1.respond.noBody")
unittest
{
    Fields none;
    static immutable string[3] methods = ["GET", "HEAD", "POST"];
    foreach (method; methods)
        foreach (status; [200, 204, 304, 404])
            foreach (kind, size; [BodySize.none, BodySize.of(3), BodySize.unknown])
            {
                auto engine = asked(method ~ " / HTTP/1.1\r\nHost: a\r\n\r\n");
                assert(!engine.respond(status, size, none).hasError);
                if (size != BodySize.none)
                {
                    assert(!engine.sendData(cast(const(ubyte)[]) "abc").hasError);
                    assert(!engine.finish.hasError);
                }
                const isHead = method == "HEAD";
                const empty = isHead || status == 204 || status == 304;
                string framing = ["Content-Length: 0\r\n", "Content-Length: 3\r\n", "Transfer-Encoding: chunked\r\n"][kind];
                if (status == 204 || empty && kind != 1)
                    framing = null;
                const body_ = empty || kind == 0 ? null : kind == 1 ? "abc" : "3\r\nabc\r\n0\r\n\r\n";
                const all = sentBy(engine);
                assert(all == text("HTTP/1.1 ", status, " ", reasonOf(status), "\r\n", framing, "\r\n", body_), all);
                assert(engine.isIdle);
            }

    // H1S2: HTTP/1.0 gets an unknown length by the end of the connection.
    auto engine = asked("GET / HTTP/1.0\r\n\r\n");
    cast(void) engine.respond(200, BodySize.unknown, none);
    cast(void) engine.sendData(cast(const(ubyte)[]) "abc");
    cast(void) engine.finish;
    assert(sentBy(engine) == "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nabc");
    assert(engine.ours == SideState.mustClose);
}

/// H1C7: what a server answers to what it refuses, and that nothing follows.
@("http1.refusals")
unittest
{
    static immutable string[2][] all = [
        ["GET / HTTP/1.1\r\n\r\n", "400 Bad Request"],
        ["GET / HTTP/2.0\r\n", "400 Bad Request"],
        ["GET / HTTP/2.0\r\n\r\n", "505 HTTP Version Not Supported"],
        ["GET / HTTP/3.0\r\nHost: a\r\n\r\n", "505 HTTP Version Not Supported"],
        ["GET / HTTP/1.1\nHost: a\r\n\r\n", "400 Bad Request"],
        ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", "501 Not Implemented"],
        ["\r\n\r\n\r\n\r\n\r\n", "400 Bad Request"],
        ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nx", "400 Bad Request"],
    ];
    foreach (one; all)
    {
        auto engine = server;
        const events = give(engine, one[0]);
        if (one[0] == all[1][0]) // H1P1: the head is not complete
        {
            assert(events == "" && !engine.hasPending);
            continue;
        }
        assert(events[$ - 6 .. $] == "failed", events);
        assert(engine.error.status != 0);
        assert(sentBy(engine) == "HTTP/1.1 " ~ one[1] ~ "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        assert(engine.ours == SideState.mustClose);
        assert(give(engine, "GET / HTTP/1.1\r\nHost: a\r\n\r\n") == "failed" && !engine.hasPending);
    }

    // Not behind an answer that has begun.
    Fields none;
    auto engine = asked("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n");
    cast(void) engine.respond(200, BodySize.of(1), none);
    flush(engine);
    assert(give(engine, "x") == "failed" && !engine.hasPending);
    assert(!engine.sendData(cast(const(ubyte)[]) "y").hasError && !engine.finish.hasError);
    assert(sentBy(engine) == "y" && !engine.isIdle);
}

/// H1U1, H1U2, H1U4: a client gives the connection away at the exact byte.
@("http1.upgrade.client")
unittest
{
    const line = RequestLine("GET", "/", upgrade: "websocket");
    enum good = "HTTP/1.1 101 \r\nupgrade: WebSocket\r\nConnection: x, Upgrade\r\n\r\n";
    enum surplus = "\x81\x01a\r\n";
    foreach (before; ["", "HTTP/1.1 103 \r\n\r\n"])
        foreach (cut; 0 .. before.length + good.length + surplus.length + 1)
        {
            auto engine = asking(line);
            const all = before ~ good ~ surplus;
            string rest;
            auto events = give(engine, all[0 .. cut], rest);
            events ~= " " ~ give(engine, rest ~ all[cut .. $], rest);
            assert(rest == surplus);
            assert(engine.theirs == SideState.handedOver && engine.ours == SideState.handedOver);
            assert(engine.status == 101 && engine.receive(null).event == Http1Event.handedOver);
            Fields none;
            refusesBusy(engine);
            assert(!engine.hasPending);
            engine.fail(HttpErrorKind.cancelled);
            assert(engine.theirs == SideState.handedOver);
        }

    foreach (bad; ["Connection: Upgrade\r\n", "Upgrade: websocket\r\n",
            "Connection: Upgrade\r\nUpgrade: h2c\r\n", "Connection: Upgrade\r\nUpgrade: websocket, h2c\r\n",
            "Connection: Upgrade\r\nUpgrade: websocket\r\nUpgrade: websocket\r\n",
            "Connection: close\r\nUpgrade: websocket\r\n"])
    {
        auto engine = asking(line);
        assert(give(engine, "HTTP/1.1 101 \r\n" ~ bad ~ "\r\n") == "failed", bad);
        assert(engine.error.kind == HttpErrorKind.protocol);
    }
    // Without an offer, even a good answer is none.
    auto engine = asking;
    assert(give(engine, good) == "failed");
    // Another status is an ordinary response.
    foreach (status; ["200", "426"])
    {
        engine = asking(line);
        assert(give(engine, "HTTP/1.1 " ~ status ~ " \r\nContent-Length: 1\r\nUpgrade: websocket\r\n\r\nx")
            == "head data[x] end");
        assert(engine.isIdle);
    }
    // A tunnel is the same, without an offer.
    engine = asking(RequestLine("CONNECT", null, TargetForm.tunnel));
    string rest;
    assert(give(engine, "HTTP/1.1 200 \r\nContent-Length: 3\r\n\r\nabc", rest) == "head handedOver" && rest == "abc");
    engine = asking(RequestLine("CONNECT", null, TargetForm.tunnel));
    assert(give(engine, "HTTP/1.1 407 \r\nContent-Length: 1\r\n\r\nx") == "head data[x] end" && engine.isIdle);
}

/// H1U3, H1U4: a server.
@("http1.upgrade.server")
unittest
{
    Fields none;
    enum good = "GET / HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n";
    enum surplus = "\x81\x80\x00";
    foreach (cut; 0 .. good.length + surplus.length + 1)
    {
        auto engine = server;
        string rest;
        cast(void) give(engine, (good ~ surplus)[0 .. cut], rest);
        cast(void) give(engine, rest ~ (good ~ surplus)[cut .. $], rest);
        assert(engine.offer == "websocket" && rest == surplus);
        const more = fieldsOf(["Sec-WebSocket-Accept", "x"]);
        assert(!engine.acceptOffer(more).hasError);
        assert(engine.receive(cast(const(ubyte)[]) rest).consumed == 0);
        assert(sentBy(engine) == "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n"
            ~ "Upgrade: websocket\r\nSec-WebSocket-Accept: x\r\n\r\n");
        assert(engine.ours == SideState.handedOver);
        assert(engine.respond(200, BodySize.none, none).hasError && engine.acceptOffer(none).hasError);
    }
    foreach (bad; ["POST / HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n",
            "GET / HTTP/1.0\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: a, b\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: a\r\nUpgrade: b\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\nx"])
    {
        auto engine = asked(bad);
        assert(engine.offer is null && engine.acceptOffer(none).error.kind == HttpErrorKind.invalidRequest);
        assert(!engine.respond(200, BodySize.none, none).hasError);
    }
}

/// HM9: what a server makes of a target.
@("http1.targets")
unittest
{
    static string[4] partsOf(string method, string target)
    {
        auto engine = server;
        const events = give(engine, method ~ " " ~ target ~ " HTTP/1.1\r\nHost: other\r\n\r\n");
        if (events == "failed")
            return ["failed", null, null, null];
        return [engine.path.idup, engine.query.idup, engine.host.text.idup, engine.port.text];
    }

    assert(partsOf("GET", "/a%20b?c?d") == ["/a%20b", "c?d", "other", "0"]);
    assert(partsOf("GET", "//a/b") == ["//a/b", "", "other", "0"]);
    assert(partsOf("GET", "HTTP://H:1/x?") == ["/x", "", "h", "1"]);
    assert(partsOf("GET", "https://[::1]?q") == ["/", "q", "::1", "0"]);
    assert(partsOf("OPTIONS", "*") == ["*", "", "other", "0"]);
    assert(partsOf("CONNECT", "h:1") == ["", "", "h", "1"]);
    foreach (bad; ["a", "ftp://h/", "http://", "http:///a", "http://u@h/", "http://h:x/", "*", "/#", "/\x7f", "/\x80", "/\t"])
        assert(partsOf("GET", bad)[0] == "failed", bad);
    foreach (bad; ["h", "h:", "/", "http://h:1/", "h:1/"])
        assert(partsOf("CONNECT", bad)[0] == "failed", bad);
}

/// HL1, HL2, HL15 to HL17 and HL19: exactly at the limit, and one beyond.
@("http1.limits")
unittest
{
    import std.array : replicate;

    // HL1: received bytes, and 32 for each field.
    ServerLimits small = {headBytes: 4096, headFields: 3};
    enum head = "GET / HTTP/1.1\r\nHost: a\r\nA: ";
    foreach (over; [0, 1])
    {
        auto engine = server(small);
        const fill = "x".replicate(4096 - 64 - head.length - 4 + over);
        const events = give(engine, head ~ fill ~ "\r\n\r\n");
        assert(events == (over ? "failed" : "head end"), events);
        if (over)
            assert(engine.error.limit == HttpLimit.headBytes && engine.error.status == 431);
    }
    foreach (over; [0, 1])
    {
        auto engine = server(small);
        const events = give(engine, "GET / HTTP/1.1\r\nHost: a\r\nA: 1\r\nB: 2\r\n" ~ (over ? "C: 3\r\n\r\n" : "\r\n"));
        assert(events == (over ? "failed" : "head end"));
        if (over)
            assert(engine.error.limit == HttpLimit.headFields && engine.error.status == 431);
    }
    // H1P3: a request line that is too long by itself, without its end.
    auto engine = server(small);
    assert(give(engine, "GET /" ~ "x".replicate(4091)) == "");
    assert(give(engine, "x") == "failed" && engine.error.status == 414);

    // HL15, HL16, HL17.
    static string chunked(string body_, ServerLimits limits, HttpLimit limit)
    {
        auto engine = server(limits);
        const events = give(engine, "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n" ~ body_);
        if (engine.theirs == SideState.failed)
            assert(engine.error.kind == HttpErrorKind.limit && engine.error.limit == limit, engine.error.rule);
        return events[$ - 3 .. $];
    }

    ServerLimits limits = {chunkLine: 10, chunkOverhead: 100, trailerBytes: 50, trailerFields: 2};
    assert(chunked("1;345678\r\nx\r\n0\r\n\r\n", limits, HttpLimit.chunkLine) == "end");
    assert(chunked("1;3456789\r\nx\r\n0\r\n\r\n", limits, HttpLimit.chunkLine) == "led");
    limits.chunkLine = 500;
    assert(chunked("1;" ~ "x".replicate(112) ~ "\r\nx\r\n0\r\n\r\n", limits, HttpLimit.chunkOverhead) == "end");
    assert(chunked("1;" ~ "x".replicate(113) ~ "\r\nx\r\n0\r\n\r\n", limits, HttpLimit.chunkOverhead) == "led");
    assert(chunked("0\r\nA: " ~ "x".replicate(11) ~ "\r\n\r\n", limits, HttpLimit.trailers) == "end");
    assert(chunked("0\r\nA: " ~ "x".replicate(12) ~ "\r\n\r\n", limits, HttpLimit.trailers) == "led");
    limits.trailerBytes = 1000;
    assert(chunked("0\r\nA: 1\r\nB: 2\r\n\r\n", limits, HttpLimit.trailers) == "end");
    assert(chunked("0\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n", limits, HttpLimit.trailers) == "led");

    // HL19, and that interim heads share HL1.
    ClientLimits few = {interimHeads: 2, headBytes: 4096};
    foreach (over; [0, 1])
    {
        auto asking = client(few);
        Fields none;
        cast(void) asking.request(RequestLine(), originOf, BodySize.none, none);
        flush(asking);
        const events = give(asking, "HTTP/1.1 103 \r\n\r\n".replicate(2 + over));
        assert(events == (over ? "interim interim failed" : "interim interim"));
        if (over)
            assert(asking.error.limit == HttpLimit.interimHeads);
    }
    auto asking = client(few);
    Fields none;
    cast(void) asking.request(RequestLine(), originOf, BodySize.none, none);
    flush(asking);
    const large = "HTTP/1.1 103 \r\nA: " ~ "x".replicate(2100) ~ "\r\n\r\n";
    assert(give(asking, large ~ large) == "interim failed" && asking.error.limit == HttpLimit.headBytes);

    // The same limits hold for what is sent.
    auto sender = client(few);
    auto fields = fieldsOf(["A", "x".replicate(4096)]);
    assert(sender.request(RequestLine(), originOf, BodySize.none, fields).error.limit == HttpLimit.headBytes);
    assert(sender.isIdle && !sender.hasPending);
}

/// HX11: whichever request for memory is refused, the error says so, nothing is
/// lost, and nothing crashes.
@("http1.noMemory")
@trusted unittest
{
    import sparkles.base.memory_source : CountingSource;

    Fields none;
    size_t refusals;
    foreach (from; 0 .. 40)
    {
        CountingSource counted;
        counted.refuseFrom = from;
        {
            auto asking = Http1Client(ClientLimits.init, counted.source);
            auto asked = Http1Server(ServerLimits.init, counted.source);
            bool refused(HttpError error)
            {
                assert(error.kind == HttpErrorKind.outOfMemory);
                ++refusals;
                return true;
            }

            bool exchange()
            {
                auto fields = fieldsOf(["Long", new char[](200).assumeUnique]);
                auto sent = asking.request(RequestLine("POST", "/"), originOf, BodySize.unknown, fields);
                if (sent.hasError)
                    return refused(sent.error);
                cast(void) asking.sendData(cast(const(ubyte)[]) "abc");
                cast(void) asking.finish;
                if (asking.theirs == SideState.failed)
                    return refused(asking.error);
                cast(void) give(asked, sentBy(asking));
                if (asked.theirs == SideState.failed)
                {
                    cast(void) sentBy(asked);
                    return refused(asked.error);
                }
                auto answered = asked.respond(200, BodySize.of(1), fields);
                if (answered.hasError)
                    return refused(answered.error);
                cast(void) asked.sendData(cast(const(ubyte)[]) "x");
                cast(void) asked.finish;
                cast(void) give(asking, sentBy(asked));
                if (asking.theirs == SideState.failed)
                    return refused(asking.error);
                assert(asking.isIdle && asked.isIdle);
                return false;
            }

            if (!exchange)
            {
                // HX14: once warm, nothing more is asked for.
                const before = counted.requests;
                assert(!exchange && counted.requests == before);
            }
        }
        assert(counted.blocks == 0);
    }
    assert(refusals > 5 && refusals < 40);
}

private string assumeUnique(char[] text) @trusted
{
    text[] = 'x';
    return cast(string) text;
}

/// Two engines talk to each other, with every cut of what they send.
@("http1.bothRoles")
unittest
{
    Fields none;
    const fields = fieldsOf(["X-A", "1"], ["X-B", ""]);
    foreach (size; 1 .. 200)
    {
        auto asking = client;
        auto answering = server;
        foreach (round; 0 .. 2)
        {
            cast(void) asking.request(RequestLine("POST", "/p?q"), originOf, BodySize.unknown, fields);
            cast(void) asking.sendData(cast(const(ubyte)[]) "request body");
            cast(void) asking.finish;
            string events, rest;
            string wire = sentBy(asking);
            while (wire.length)
            {
                const n = size < wire.length ? size : wire.length;
                events ~= give(answering, rest ~ wire[0 .. n], rest);
                wire = wire[n .. $];
            }
            assert(rest.length == 0 && answering.theirs == SideState.done);
            assert(answering.method == "POST" && answering.query == "q" && answering.fields.get("x-b").isSingle);
            cast(void) answering.respond(200, BodySize.of(8), fields);
            cast(void) answering.sendData(cast(const(ubyte)[]) "response");
            cast(void) answering.finish;
            wire = sentBy(answering);
            while (wire.length)
            {
                const n = size < wire.length ? size : wire.length;
                events ~= give(asking, rest ~ wire[0 .. n], rest);
                wire = wire[n .. $];
            }
            assert(asking.isIdle && answering.isIdle);
        }
    }
}
