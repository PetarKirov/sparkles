# `sparkles:http`

`sparkles:http-event-horizon` is an HTTP client for fibers of
[`sparkles:event-horizon`](../event-horizon/index.md). A request looks like a
blocking call and costs a fiber rather than a thread. Bodies are read and sent
piece by piece, so a large download needs no large buffer, and every wait has a
time limit. HTTPS uses [`sparkles:tls`](../tls/index.md), which checks the
server against what the operating system trusts.

```d
auto done = withHttpClient!((ref client) {
    auto got = client.get("https://example.org/packages.json");
    if (got.hasError)
        return report(got.error);               // no answer arrived
    writeln(got.value.status);                  // any answer is a success, 404 as well
    // …
})(sched);
```

Everything is `@safe nothrow @nogc`. Errors are values.

`sparkles:http` is the protocol below it, without I/O: messages, URLs, and
engines for both ends of an HTTP/1.1 connection. Use it alone to speak HTTP over
something that is no socket.

## What works today

| Part                                                                                 | State   |
| ------------------------------------------------------------------------------------ | ------- |
| HTTP/1.1, HTTPS, Unix-domain sockets, streamed bodies, upgrades to other protocols   | works   |
| Kept connections, retries, redirects, credentials, proxies, decoding of gzip/br/zstd | works   |
| A client for programs without an event loop                                          | works   |
| HTTP/2, HTTP/3, the server                                                           | planned |

It runs on Linux, macOS, Android and Windows.

The [delivery plan](../../specs/http/PLAN.md) has the order.

## Pages

| Page                                               | For                                                               |
| -------------------------------------------------- | ----------------------------------------------------------------- |
| [Make requests](./how-to/make-requests.md)         | a recipe for each thing that the client can do                    |
| [Client specification](../../specs/http/client.md) | the contract of the client, requirement by requirement            |
| [HTTP specification](../../specs/http/SPEC.md)     | what both roles and all versions have in common, with every limit |
| [`sparkles:websocket`](../websocket/index.md)      | conversations that go both ways, on the same client               |

[`fetch.d`](../../../libs/http-event-horizon/examples/fetch.d) is a complete
program that writes a URL's content to standard output. It needs no event loop.
[`android-fetch.d`](../../../libs/http-event-horizon/examples/android-fetch.d) is
an Android app.

## A client and a server in one program

The server here is a fiber that answers one request with fixed bytes:

```d
#!/usr/bin/env dub
/+ dub.sdl:
    name "http_round_trip"
    dependency "sparkles:event-horizon" path="../../.."
    dependency "sparkles:http-event-horizon" path="../../.."
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/

import core.lifetime : move;
import std.array : appender;
import std.conv : text;
import std.stdio : writeln;

import sparkles.event_horizon;
import sparkles.http.client;

void answerOnce(Listener)(ref Listener listener)
{
    auto stream = listener.accept;
    if (stream.hasError)
        return;
    ubyte[1024] request;
    cast(void) stream.value.recvInto(request[]);
    cast(void) stream.value.sendAll(cast(const(ubyte)[])
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 6\r\n\r\nhello\n");
}

void main()
{
    Sched sched;
    assert(!Sched.create(sched).hasError);
    cast(void) sched.run(() {
        auto system = systemRow(sched);
        auto listener = move(system.cap!"net".listen(ipv4("127.0.0.1", 0)).value);
        const url = text("http://127.0.0.1:", listener.localAddress.value.port, "/greeting");

        cast(void) withScope!((ref sc) {
            sc.spawn(() { answerOnce(listener); });
            cast(void) withHttpClient!((ref client) {
                auto got = client.get(url);
                if (got.hasError)
                    return writeln(text(got.error));
                writeln(got.value.status, " ", got.value.fields.get("content-type").value);

                auto content = appender!(ubyte[]);
                auto read = got.value.readAll(content, maximum: 1024);
                writeln(read.hasError ? text(read.error) : cast(const(char)[]) content[]);
            })(sched);
        })(sched);
    });
}
```

```ansi
200 text/plain
hello
```
