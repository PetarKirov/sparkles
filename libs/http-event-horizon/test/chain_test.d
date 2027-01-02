/// What one call makes of failures, redirects, credentials and proxies: sections 5 to 10
/// of `docs/specs/http/client.md`.
module chain_test;

version (unittest)  :

import core.time : Duration, hours, MonoTime, msecs, seconds;
import std.algorithm : canFind, count, filter, startsWith;
import std.array : array;
import std.conv : text;

import sparkles.event_horizon;
import sparkles.http;
import sparkles.http.body_source;
import sparkles.http.client;
import sparkles.http.observe : AttemptSeen, NewFields, RequestSeen;

import scenario;

private enum Reply dies = Reply(null, ends: true);

private Duration passed(ref World world) => world.now - MonoTime.zero;

// ── repeating ───────────────────────────────────────────────────────────────

/// HC22, HC23: a request on a used connection that died is repeated once, if that is
/// harmless and its body is still there.
@("retry.deadConnection")
@system unittest
{
    static immutable string[] methods = ["GET", "HEAD", "OPTIONS", "TRACE", "PUT", "DELETE", "POST", "PATCH", "get"];
    foreach (i, method; methods)
        foreach (isMarked; [false, true])
            foreach (isReset; [false, true])
                withClient!((ref client, ref world, servers) {
                    assert(client.get("http://h.test/first").value.status == 200);
                    Request request = {url: "http://h.test/", method: method, repeatable: isMarked};
                    auto got = client.send(request);
                    const isRepeated = i < 6 || isMarked;
                    assert(servers.asked.length == (isRepeated ? 3 : 2) && servers.connections == servers.asked.length - 1);
                    if (!isRepeated)
                    {
                        assert(got.error.kind == (isReset ? HttpErrorKind.reset : HttpErrorKind.truncated));
                        assert(got.error.attempts.count == 1 && got.error.processed == Processed.unknown);
                        return;
                    }
                    assert(got.value.status == 200 && !got.value.timings.isReused);
                    auto attempts = got.value.attempts;
                    assert(attempts.count == 2 && attempts.failed.length == 1);
                    assert(attempts.failed[0].kind == (isReset ? HttpErrorKind.reset : HttpErrorKind.truncated));
                })((Asked a) => a.nth == 2 ? Reply(null, ends: !isReset, resets: isReset) : ok(null));
}

/// HC19, HC23: what is not repeated, and how often at most.
@("retry.atMost")
@system unittest
{
    // A new connection that dies proves nothing.
    withClient!((ref client, ref world, servers) {
        const error = client.get("http://h.test/").error;
        assert(error.kind == HttpErrorKind.truncated && error.attempts.count == 1 && servers.asked.length == 1);
    })((Asked a) => dies);
    // The one that replaces a dead one is new.
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/").value.status == 200);
        const error = client.get("http://h.test/").error;
        assert(error.attempts.count == 2 && error.attempts.failed.length == 1 && servers.asked.length == 3);
        assert(text(error).canFind("attempts: 2"));
    })((Asked a) => a.connection == 1 && a.nth == 1 ? ok : dies);
    // The server had begun to answer.
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/").value.status == 200);
        assert(client.get("http://h.test/").error.attempts.count == 1);
    })((Asked a) => a.nth == 1 ? ok : Reply("HTTP/1.1 2", ends: true));
    // Silence is not death.
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/").value.status == 200);
        const error = client.get("http://h.test/").error;
        assert(error.kind == HttpErrorKind.timeout && error.attempts.count == 1);
    })((Asked a) => a.nth == 1 ? ok : ok("ok", null, 1.hours));
}

/// HC10, HC23: a body is sent again from its start, or not at all.
@("retry.body")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/").value.status == 200);
        Request request = {url: "http://h.test/", method: "PUT"};
        auto source = BytesBody("content");
        assert(client.send(request, source).value.attempts.count == 2);
        assert(servers.asked[1].content == "content" && servers.asked[2].content == "content");

        auto slow = SlowBody(&world, 1.msecs, ["content"]);
        const error = client.send(request, slow).error;
        assert(error.attempts.count == 1 && servers.asked.length == 4);
    })((Asked a) => a.nth == 2 ? dies : ok);
}

private ClientConfig* patient(uint attempts)
    => new ClientConfig(retry: RetryPolicy(attempts, 1.seconds, 10.seconds));

/// HC24: repeating after a refusal has to be asked for.
@("retry.policy")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/").value.status == 503 && servers.asked.length == 1);
    })((Asked a) => status(503));

    foreach (code; [429, 503])
        withClient!((ref client, ref world, servers) {
            auto got = client.get("http://h.test/");
            assert(got.value.status == 200 && got.value.attempts.count == 3 && servers.connections == 1);
            foreach (end; got.value.attempts.failed)
                assert(end.status == code && end.kind == HttpErrorKind.none);
            // Between a half and all of one second, then of two.
            assert(passed(world) >= 1500.msecs && passed(world) <= 3.seconds);
        })((Asked a) => a.nth < 3 ? status(code) : ok, patient(5));

    // Other failures, and requests that may do harm.
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/500").value.status == 500);
        assert(client.send(post).value.status == 503 && servers.asked.length == 2);
        Request request = post;
        request.repeatable = true;
        assert(client.send(request).value.status == 503 && servers.asked.length == 7);
    })((Asked a) => status(a.target == "/500" ? 500 : 503), patient(5));
}

/// HC24: the server's own wish, up to the longest delay.
@("retry.retryAfter")
@system unittest
{
    void asked(string value, uint attempts, Duration least, Duration most)
    {
        withClient!((ref client, ref world, servers) {
            auto got = client.get("http://h.test/");
            assert(got.value.attempts.count == attempts && got.value.status == (attempts == 1 ? 503 : 200));
            assert(passed(world) >= least && passed(world) <= most, text(passed(world)));
        })((Asked a) => a.nth == 1 ? status(503, text("Retry-After: ", value, "\r\n")) : ok, patient(2));
    }

    asked("7", 2, 7.seconds, 7.seconds);
    asked("0", 2, 500.msecs, 1.seconds);
    asked("10", 2, 10.seconds, 10.seconds);
    asked("11", 1, Duration.zero, Duration.zero);
    asked("soon", 2, 500.msecs, 1.seconds);

    // Not beyond the time for everything.
    withClient!((ref client, ref world, servers) {
        Request request = {url: "http://h.test/", times: {total: 5.seconds}};
        assert(client.send(request).value.status == 503 && passed(world) == Duration.zero);
    })((Asked a) => status(503, "Retry-After: 6\r\n"), patient(2));
}

/// HC24: a failure to connect, and the budget.
@("retry.connect")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.refuse));
        const error = client.get("http://h.test/").error;
        assert(error.kind == HttpErrorKind.connect && error.attempts.count == 4 && world.net.attempts.length == 4);
        assert(client.get("http://unknown.test/").error.attempts.count == 4);
        assert(client.send(post).error.attempts.count == 1);

        // Six of ten are left, and ten requests earn one.
        uint made;
        foreach (_; 0 .. 20)
            made += client.get("http://h.test/").error.attempts.count;
        assert(made >= 20 + 6 && made <= 20 + 9, text(made));
    })((Asked a) => ok, patient(4));
}

/// Cancelled while it waits for the next attempt.
@("retry.cancelled")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        cast(void) withDeadline!((ref sc) {
            const error = client.get("http://h.test/").error;
            assert(error.kind == HttpErrorKind.cancelled && error.attempts.count == 1);
            assert(error.attempts.failed[0].status == 503);
        })(*world.sched, 100.msecs);
        assert(passed(world) == 100.msecs);
    })((Asked a) => status(503), patient(4));
}

// ── redirects ───────────────────────────────────────────────────────────────

private Reply to(string location, uint code = 302) => status(code, text("Location: ", location, "\r\n"));

private ClientConfig* following(uint n = 10) => new ClientConfig(followRedirects: n, trust: trust);

/// HC26, HC27: a chain over several origins, and what the program hears of it.
@("redirect.chain")
@system unittest
{
    Reply answer(Asked a)
    {
        switch (a.target)
        {
            case "/1": return to("/2?x#y");
            case "/2?x": return to("//g.test/3", 301);
            case "/3": return to("https://h.test/4", 307);
            case "/4": return to("https://g.test/5", 308);
            default: return ok;
        }
    }

    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/1");
        assert(got.value.status == 302 && got.value.redirectStop == RedirectStop.none);
        assert(got.value.fields.get("Location").value == "/2?x#y" && servers.asked.length == 1);
    })(&answer);

    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/1");
        assert(!got.hasError, text(got.error));
        assert(got.value.status == 200 && bodyOf(got.value) == "ok" && got.value.redirectStop == RedirectStop.none);
        assert(servers.log == ["h GET /1", "h GET /2?x", "g GET /3", "hs GET /4", "gs GET /5"], text(servers.log));
        assert(got.value.url.origin.host.text == "g.test" && got.value.url.target == "/5");
        assert(got.value.attempts.count == 5 && got.value.attempts.failed.length == 0);
        assert(servers.asked[1].connection == 1, "the first answer was read to its end");
    })(&answer, following);

    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/1");
        assert(got.value.status == 307 && got.value.redirectStop == RedirectStop.tooMany);
        assert(got.value.url.target == "/3");
    })(&answer, following(2));
}

/// HC27: the method and the body of the next request.
@("redirect.method")
@system unittest
{
    foreach (code; [301, 302, 303, 307, 308])
        withClient!((ref client, ref world, servers) {
            Fields fields;
            cast(void) fields.add("Content-Type", "text/plain");
            cast(void) fields.add("X-Other", "1");
            Request request = {url: "http://h.test/form", method: "POST", fields: &fields};
            auto source = BytesBody("content");
            auto got = client.send(request, source);
            const keeps = code >= 307;
            assert(got.value.status == 200 && servers.asked.length == 3);
            foreach (ref a; servers.asked[1 .. $])
            {
                assert(a.method == (keeps ? "POST" : "GET") && a.content == (keeps ? "content" : null));
                assert((a.field("Content-Type") == "text/plain") == keeps && a.field("X-Other") == "1");
                assert((a.field("Content-Length") is null) == !keeps);
            }
        })((Asked a) => a.target == "/form" ? to("/next", code) : a.target == "/next" ? to("/last", 307) : ok, following);

    // A body that cannot be sent again.
    withClient!((ref client, ref world, servers) {
        auto source = SlowBody(&world, Duration.zero, ["content"]);
        auto got = client.send(post, source);
        assert(got.value.status == 307 && got.value.redirectStop == RedirectStop.bodyIsGone);
        auto other = SlowBody(&world, Duration.zero, ["content"]);
        auto made = client.open(post, BodySize.of(1));
        assert(!made.value.write(cast(const(ubyte)[]) "x").hasError && !made.value.finish.hasError);
        assert(!made.value.receive.hasError && made.value.response.status == 307);
        assert(made.value.response.redirectStop == RedirectStop.bodyIsGone);
    })((Asked a) => to("/next", 307), following);

    // It need not be sent again if the next request has none.
    foreach (code; [301, 302, 303])
        withClient!((ref client, ref world, servers) {
            auto source = SlowBody(&world, Duration.zero, ["content"]);
            auto got = client.send(post, source);
            assert(got.value.status == 200 && servers.log == ["h POST /", "h GET /next", "h GET /last"]);
        })((Asked a) => a.target == "/" ? to("/next", code) : a.target == "/next" ? to("/last", 307) : ok, following);
}

/// HC27: every reason to stop.
@("redirect.stops")
@system unittest
{
    void stops(Reply reply, RedirectStop why, uint asked = 1, string url = "https://h.test/", string method = "GET")
    {
        withClient!((ref client, ref world, servers) {
            auto got = client.send(Request(url, method));
            assert(!got.hasError, text(got.error));
            assert(got.value.status == 303 && got.value.redirectStop == why, text(got.value.redirectStop));
            assert(servers.asked.length == asked);
            assert(got.value.attempts.count == asked);
        })((Asked a) => reply, following);
    }

    stops(to("http://h.test/", 303), RedirectStop.leavesHttps);
    stops(to("", 303), RedirectStop.sameAgain);
    stops(to("/", 303), RedirectStop.sameAgain);
    stops(to("/#x", 303), RedirectStop.sameAgain);
    stops(to("ftp://h.test/", 303), RedirectStop.badLocation);
    stops(to("http://user@h.test/", 303), RedirectStop.badLocation);
    stops(status(303), RedirectStop.badLocation);
    stops(status(303, "Location: /a\r\nLocation: /b\r\n"), RedirectStop.badLocation);
    // A form that leads to its own URL is followed once.
    stops(to("/", 303), RedirectStop.sameAgain, 2, "http://h.test/", "POST");

    // HL27: as many as the client follows, and no client follows more than it remembers.
    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/");
        assert(got.value.redirectStop == RedirectStop.tooMany && servers.asked.length == mostRedirects + 1);
    })((Asked a) => to(text("/", a.nth)), following(mostRedirects));
    simulated((ref world) {
        auto made = withHttpClient!((ref client) { assert(false); })(*world.sched, world.row, *following(mostRedirects + 1));
        assert(made.error.kind == HttpErrorKind.invalidRequest && made.error.limit == HttpLimit.redirects);
    });

    // A loop over two origins.
    withClient!((ref client, ref world, servers) {
        auto got = client.get("http://h.test/");
        assert(got.value.redirectStop == RedirectStop.sameAgain && servers.log == ["h GET /", "g GET /"]);
    })((Asked a) => to(a.server == "h" ? "http://g.test/" : "http://h.test/"), following);
}

/// HC32: a server cannot send the client where the filter does not let it go, however it
/// spells the address.
@("redirect.filtered")
@system unittest
{
    foreach (i, target; ["http://2852039166/", "http://0xa9.0xfe.0xa9.0xfe/", "http://169.254.169.254/",
        "http://[::ffff:169.254.169.254]/", "http://[::1]/", "http://h.test/", "//localhost/"])
        served((Asked a) => to(target), (ref world, servers) {
            cast(void) withHttpClient!((ref client) {
                auto got = client.get("http://public.test/");
                // A number that stands for an address is no host at all (HU2).
                if (i < 2)
                    assert(got.value.status == 302 && got.value.redirectStop == RedirectStop.badLocation, target);
                else
                    assert(got.error.kind == HttpErrorKind.connect && got.error.io.kind == ErrorKind.addressRefused, target);
                assert(servers.asked.length == 1);
            })(*world.sched, world.row, *following, PublicAddressesOnly.init);
            foreach (attempt; world.net.attempts)
                assert(attempt.to == ipv4("93.184.216.34", 80), target);
        });
}

/// HC28: secrets go to the origin that they are for, and to none that the chain came back to.
@("redirect.credentials")
@system unittest
{
    static immutable Credential[2] common = [
        Credential("http://h.test", "client-h"), Credential("http://g.test:80/ignored", "client-g"),
    ];
    static immutable Credential[1] own = [Credential("http://g.test", "key", "X-Key")];
    auto config = following;
    config.authorizations = common[];
    Fields fields;
    cast(void) fields.add("Cookie", "secret");
    cast(void) fields.add("X-Private", "secret", sensitive: true);
    cast(void) fields.add("X-Other", "1");

    withClient!((ref client, ref world, servers) {
        Request request = {url: "http://h.test/1", fields: &fields, authorizations: own[]};
        assert(client.send(request).value.status == 200);
        assert(servers.log == ["h GET /1", "h GET /2", "g GET /3", "g GET /4", "h GET /5", "g GET /6"]);
        foreach (i, ref a; servers.asked)
        {
            assert((a.field("Cookie") == "secret") == (i < 2) && (a.field("X-Private") == "secret") == (i < 2));
            assert(a.field("X-Other") == "1" && a.head.canFind("secret") == (i < 2));
            assert(a.field("Authorization") == (i < 2 ? "client-h" : i < 4 ? "client-g" : null), text(i));
            assert(a.field("X-Key") == (i == 2 || i == 3 ? "key" : null));
        }
        assert(servers.asked.length == 6);
    })((Asked a) {
        switch (a.target)
        {
            case "/1": return to("/2");
            case "/2": return to("http://g.test/3");
            case "/3": return to("/4");
            case "/4": return to("http://h.test/5");
            case "/5": return to("http://g.test/6");
            default: return ok;
        }
    }, config);

    // The program's own field comes before a credential, and the request's before the client's.
    withClient!((ref client, ref world, servers) {
        Fields mine;
        cast(void) mine.add("authorization", "field");
        static immutable Credential[1] request = [Credential("http://h.test", "request")];
        assert(client.send(Request("http://h.test/", fields: &mine, authorizations: request[])).value.status == 200);
        assert(client.send(Request("http://h.test/", authorizations: request[])).value.status == 200);
        assert(servers.asked[0].head.count("uthorization") == 1 && servers.asked[0].field("authorization") == "field");
        assert(servers.asked[1].field("Authorization") == "request");
        static immutable Credential[1] wrong = [Credential("h.test", "x")];
        assert(client.send(Request("http://h.test/", authorizations: wrong[])).error.kind == HttpErrorKind.invalidRequest);
    })((Asked a) => ok, config);
}

/// HC32, HC40: neither the way nor the filter can be escaped by a redirect.
@("redirect.ways")
@system unittest
{
    foreach (location; ["http://169.254.169.254/", "http://h.test/", "http://[::ffff:169.254.169.254]/"])
        served((Asked a) => to(location), (ref world, servers) {
            cast(void) withHttpClient!((ref client) {
                const error = client.get("http://public.test/").error;
                assert(error.kind == HttpErrorKind.connect && error.io.kind == ErrorKind.addressRefused);
                assert(error.attempts.count == 2 && !text(error).canFind("169"));
            })(*world.sched, world.row, *following, PublicAddressesOnly.init);
            assert(servers.asked.length == 1 && world.net.attempts.length == 1);
        });

    withClient!((ref client, ref world, servers) {
        Request request = {url: "http://g.test/", unixSocket: "/run/none"};
        assert(client.send(request).error.io.kind == ErrorKind.notFound);
        request = Request("http://h.test/", unixSocket: "/run/h.sock");
        together!((ref sc) {
            sc.spawn(() {
                auto listener = world.net.listen(unixSocket("/run/h.sock").value);
                auto stream = listener.value.accept;
                play(stream.value, world, [expect("GET / HTTP/1.1\r\nHost: h.test\r\nUser-Agent: sparkles-http\r\n\r\n"),
                    send(to("http://g.test/").bytes)]);
            });
            cast(void) world.row.cap!"clock".sleep(1.msecs);
            assert(client.send(request).value.status == 200 && servers.log == ["g GET /"]);
        })(*world.sched);
    })((Asked a) => ok, following);
}

// ── proxies ─────────────────────────────────────────────────────────────────

private ClientConfig* through(string proxy, string bypass = null, uint follow = 0)
{
    auto rules = new ProxyRules;
    auto made = ProxyRules.create(proxy, proxy, bypass);
    assert(!made.hasError);
    import core.lifetime : move;

    *rules = move(made.value);
    return new ClientConfig(proxies: rules, trust: trust, followRedirects: follow);
}

/// HC31: what the proxy sees, and what the origin does.
@("proxy.ways")
@system unittest
{
    static immutable Credential[1] mine = [Credential("https://h.test", "origin-secret")];
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/a?b").value.status == 200);
        auto plain = servers.asked[0];
        assert(plain.server == "p" && plain.target == "http://h.test/a?b" && plain.field("Host") == "h.test");
        assert(plain.field("Proxy-Authorization") == "Basic dTpw");

        Request request = {url: "https://h.test/a?b", authorizations: mine[]};
        auto got = client.send(request);
        assert(!got.hasError, text(got.error));
        const tunnel = servers.asked[1], inner = servers.asked[2];
        assert(tunnel.server == "p" && tunnel.head.canFind("CONNECT h.test:443 HTTP/1.1\r\nHost: h.test:443"));
        assert(tunnel.field("Proxy-Authorization") == "Basic dTpw" && !tunnel.head.canFind("origin-secret"));
        assert(inner.server == "hs" && inner.target == "/a?b" && inner.field("Authorization") == "origin-secret");
        assert(inner.field("Proxy-Authorization") is null && inner.field("Host") == "h.test");
        destroy(got);

        // HC13: connections are not shared between origins, not even to the proxy.
        assert(client.send(request).value.timings.isReused);
        assert(client.get("https://g.test/").value.status == 200);
        assert(client.get("http://g.test/").value.status == 200);
        assert(client.get("http://h.test/").value.timings.isReused && client.connections == 4);
        foreach (attempt; world.net.attempts)
            assert(attempt.to == ipv4("10.0.0.9", 3128));
    })((Asked a) => a.method != "CONNECT" ? ok
        : Reply("HTTP/1.1 200 Go\r\n\r\n", tunnelTo: a.target == "h.test:443" ? "hs" : "gs"),
        through("http://u:p@proxy.test:3128"));
}

/// HC30: the list of exceptions, also for the target of a redirect.
@("proxy.bypass")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://g.test/").value.status == 200);
        assert(servers.log == ["g GET /", "p GET http://h.test/", "g GET /last"], text(servers.log));
        assert(servers.asked[1].field("Proxy-Authorization") == "Basic dTpw");
        assert(servers.asked[0].field("Proxy-Authorization") is null);
        assert(servers.asked[2].field("Proxy-Authorization") is null);
    })((Asked a) => a.server == "p" ? to("http://g.test/last") : a.target == "/" ? to("http://h.test/") : ok,
        through("http://u:p@proxy.test:3128", "g.test", 5));
}

/// HC31: an answer of the proxy is never the origin's.
@("proxy.refuses")
@system unittest
{
    void refused(Reply reply, uint status)
    {
        withClient!((ref client, ref world, servers) {
            const error = client.get("https://h.test/").error;
            assert(error.kind == HttpErrorKind.proxy && error.status == status, text(error));
            assert(error.phase == HttpPhase.connect && error.processed == Processed.no);
            assert(client.connections == 0 && servers.asked.length == 1);
        })((Asked a) => reply, through("proxy.test:3128", null, 5));
    }

    refused(status(407), 407);
    refused(to("https://g.test/"), 302);
    refused(Reply("HTTP/1.1 200 Go\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"), 0);
    refused(Reply("SSH-2.0-x\r\n\r\n"), 0);
    refused(dies, 0);

    withClient!((ref client, ref world, servers) {
        const error = client.get("https://h.test/").error;
        assert(error.kind == HttpErrorKind.timeout && error.phase == HttpPhase.connect, text(error));
        assert(passed(world) == 10.seconds, text(passed(world)));
    })((Asked a) => ok("", null, 1.hours), through("proxy.test:3128"));

    // For a request in clear text the proxy's answer is an answer.
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/").value.status == 407);
    })((Asked a) => status(407), through("proxy.test:3128"));

    // HC32
    served((Asked a) => ok, (ref world, servers) {
        auto outcome = withHttpClient!((ref client) {})(*world.sched, world.row, *through("proxy.test"),
            PublicAddressesOnly.init);
        assert(outcome.error.kind == HttpErrorKind.invalidRequest);
    });
}

/// HC39: an upgrade needs a tunnel for both schemes.
@("proxy.upgrade")
@system unittest
{
    foreach (isSecure; [false, true])
        withClient!((ref client, ref world, servers) {
            auto got = client.upgrade(Request(isSecure ? "https://h.test/" : "http://h.test/"), "echo");
            assert(!got.hasError, text(got.error));
            const string[] wanted = isSecure ? ["p CONNECT h.test:443", "hs GET /"]
                : ["p CONNECT h.test:80", "h GET /"];
            assert(got.value.isAccepted && servers.log == wanted);
            auto connection = got.value.takeConnection;
            assert(connection.isSecure == isSecure);
            connection.close();
        })((Asked a) => a.method == "CONNECT" ? Reply("HTTP/1.1 200 Go\r\n\r\n", tunnelTo: isSecure ? "hs" : "h")
            : Reply("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: echo\r\n\r\n"), through("proxy.test:3128"));
}

/// HC39: an offer is repeated and redirected like any request.
@("upgrade.chain")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        assert(client.get("http://h.test/first").value.status == 200);
        auto got = client.upgrade(Request("http://h.test/dies"), "echo");
        assert(got.value.isAccepted && got.value.response.attempts.count == 3);
        assert(servers.log == ["h GET /first", "h GET /dies", "h GET /dies", "g GET /last"], text(servers.log));
        foreach (ref a; servers.asked[1 .. $])
            assert(a.field("Upgrade") == "echo");
    })((Asked a) => a.target == "/last" ? Reply("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: echo\r\n\r\n")
        : a.target == "/first" ? ok : a.nth == 2 ? dies : to("http://g.test/last"), following);
}

// ── observing ───────────────────────────────────────────────────────────────

/// HC36: the times of an exchange whose every step takes its own time.
@("observe.timings")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        world.row.cap!"resolver".answer("slow.test", AddressFamily.ipv4, [ipv4("10.0.0.1", 0)], 1.seconds);
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.listener, 2.seconds));
        auto got = client.get("http://slow.test/");
        cast(void) world.row.cap!"clock".sleep(1.seconds);
        assert(bodyOf(got.value) == "ok");
        const t = got.value.timings;
        static Duration at(MonoTime time) => time - MonoTime.zero;
        assert(at(t.queued) == Duration.zero && at(t.resolved) == 1.seconds && at(t.connected) == 3.seconds);
        assert(at(t.obtained) == 3.seconds && t.secured == Timings.never);
        assert(at(t.headSent) == 3.seconds && at(t.bodySent) == 3.seconds);
        assert(at(t.firstByte) == 7.seconds && at(t.headReceived) == 7.seconds && at(t.bodyReceived) == 8.seconds);
        assert(t.answeredIn == HttpVersion.http11);
        assert(!t.isReused && t.address == ipv4("10.0.0.1", 80));
    })((Asked a) => ok("ok", null, 4.seconds));
}

private struct Log
{
    string[]* lines;

    void requestStarted(in RequestSeen r) { *lines ~= text("request ", r.number, " ", r.method, " ", r.path); }
    void attemptStarted(in RequestSeen r) { *lines ~= text("attempt ", r.attempt, " ", r.origin.host.text, r.path); }

    void addFields(in RequestSeen r, ref NewFields fields)
    {
        cast(void) fields.add("Trace", text(r.number, "-", r.attempt));
    }

    void attemptEnded(in AttemptSeen a) { *lines ~= text("ended ", a.attempt, " ", a.status, " ", a.error); }
    void requestEnded(in AttemptSeen a) { *lines ~= text("over ", a.number, " ", a.status, " ", a.error); }
    void connectionOpened(in Origin o, in Timings t) { *lines ~= text("open ", o.host.text); }
    void connectionClosed(in Origin o) { *lines ~= text("close ", o.host.text); }
}

/// HC37: what an observer hears, and that no secret is in it.
@("observe.hooks")
@system unittest
{
    string[] lines;
    served((Asked a) => a.server == "h" ? to("http://g.test/b?secret") : a.field("Trace") == "1-2" ? ok : dies,
        (ref world, servers) {
            cast(void) withHttpClient!((ref client) {
                assert(client.get("http://h.test/a?secret").value.status == 200);
                assert(client.get("http://g.test/").error.attempts.count == 2);
                assert(client.get("http://unknown.test/").error.kind == HttpErrorKind.resolve);
            })(*world.sched, world.row, *following, AnyAddress.init, Log(&lines));
            assert(servers.asked[0].field("Trace") == "1-1" && servers.asked[1].field("Trace") == "1-2");
        });
    // A connection closes on a fiber of its own.
    assert(lines.count("close g.test") == 2 && lines.count("close h.test") == 1);
    assert(lines.filter!(l => !l.startsWith("close")).array == [
        "request 1 GET /a", "attempt 1 h.test/a", "open h.test", "ended 1 302 none",
        "attempt 2 g.test/b", "open g.test", "ended 2 200 none", "over 1 200 none",
        "request 2 GET /", "attempt 1 g.test/", "ended 1 0 truncated", "attempt 2 g.test/",
        "open g.test", "ended 2 0 truncated", "over 2 0 truncated",
        "request 3 GET /", "attempt 1 unknown.test/", "ended 1 0 resolve", "over 3 0 resolve",
    ], text(lines));

    // A connection that was handed over ends when its owner closes it.
    lines = null;
    served((Asked a) => Reply("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: echo\r\n\r\n"), (ref world, servers) {
        cast(void) withHttpClient!((ref client) {
            foreach (_; 0 .. 2)
            {
                auto got = client.upgrade(Request("http://h.test/"), "echo");
                auto connection = got.value.takeConnection;
                assert(lines.count("close h.test") == _);
                connection.close();
                cast(void) world.row.cap!"clock".sleep(1.msecs);
                assert(lines.count("close h.test") == _ + 1);
            }
        })(*world.sched, world.row, ClientConfig.init, AnyAddress.init, Log(&lines));
    });
    assert(lines.count("open h.test") == 2 && lines.count("close h.test") == 2);
}

// ── everywhere ──────────────────────────────────────────────────────────────

/// A chain with a tunnel, a redirect, a refusal and a dead connection.
private Reply eventful(Asked a)
{
    if (a.method == "CONNECT")
        return Reply("HTTP/1.1 200 Go\r\n\r\n", tunnelTo: "hs");
    if (a.server == "hs")
        return a.target == "/" ? to("https://g.test/refuses", 307) : ok;
    if (a.target == "/refuses")
        return a.nth == 1 ? status(503) : a.nth == 2 ? dies : ok;
    return ok;
}

private ClientConfig* eventfulConfig()
{
    static immutable Credential[1] mine = [Credential("https://h.test", "x")];
    auto config = through("proxy.test:3128", "g.test", 3);
    config.retry = RetryPolicy(4, 1.seconds, 10.seconds);
    config.authorizations = mine[];
    return config;
}

/// HC21: a whole chain cancelled at each of its waits.
@("chain.cancelledEverywhere")
@system unittest
{
    static uint run(uint at, out bool whole)
    {
        uint waits;
        bool finished;
        served((Asked a) => a.connection > 2 ? ok : eventful(a), (ref world, servers) {
            together!((ref mine) {
                bool cancelled;
                world.sched.atWait(world.sched.waits + at, () { cancelled = true; mine.cancel(); });
                const before = world.sched.waits;
                auto made = withHttpClient!((ref client) {
                    Request request = {url: "https://h.test/", method: "PUT"};
                    auto source = BytesBody("content");
                    auto got = client.send(request, source);
                    if (got.hasError)
                    {
                        assert(cancelled && got.error.kind == HttpErrorKind.cancelled, text(got.error));
                        return;
                    }
                    auto piece = got.value.read;
                    assert(piece.hasValue ? piece.value == "ok" : cancelled && piece.error.kind == HttpErrorKind.cancelled);
                    finished = piece.hasValue && got.value.attempts.count == 4;
                    assert(finished || cancelled, text(servers.log, got.value.attempts));
                })(*world.sched, world.row, *eventfulConfig);
                assert(!made.hasError, text(made.error));
                waits = world.sched.waits - before;
            })(*world.sched);
        }, SimLink(latency: 10.msecs));
        whole = finished;
        return waits;
    }

    bool whole;
    const waits = run(uint.max / 2, whole);
    assert(whole && waits > 20, text(waits));
    uint cut;
    foreach (at; 1 .. waits + 1)
    {
        cast(void) run(at, whole);
        cut += !whole;
    }
    assert(cut > waits / 2);
}

/// HX14: the same without memory, from each request for it on.
@("chain.noMemory")
@system unittest
{
    import sparkles.base.memory_source : CountingSource;

    static CountingSource counted;
    counted = CountingSource.init;
    auto config = eventfulConfig;
    config.memory = counted.source;
    size_t needed;
    for (size_t from; ; ++from)
    {
        bool whole;
        counted.requests = 0;
        counted.refuseFrom = from;
        served((Asked a) => a.connection > 2 ? ok : eventful(a), (ref world, servers) {
            auto done = withHttpClient!((ref client) {
                Request request = {url: "https://h.test/", method: "PUT"};
                auto source = BytesBody("content");
                auto got = client.send(request, source);
                if (got.hasError)
                    return assert(got.error.kind == HttpErrorKind.outOfMemory, text(from, got.error));
                // Without memory for the next URL the redirect is the answer.
                if (got.value.redirectStop == RedirectStop.noMemory)
                    return;
                whole = bodyOf(got.value) == "ok";
            })(*world.sched, world.row, *config);
            assert(!done.hasError || from < 3);
        });
        assert(counted.blocks == 0);
        if (whole)
            break;
        ++needed;
        assert(needed < 1000);
    }
    assert(needed > 10, text(needed));
}
