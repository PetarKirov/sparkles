# `sparkles:websocket`

A WebSocket is a connection on which both sides send messages whenever they
want. It begins as an HTTP request, so it passes wherever HTTP does.
`sparkles:websocket-event-horizon` is a client for fibers of
[`sparkles:event-horizon`](../event-horizon/index.md). It connects through a
client of [`sparkles:http`](../http/index.md), and so has its encryption, time
limits and Unix-domain sockets.

```d
auto done = withHttpClient!((ref client) {
    auto socket = connectWebSocket(client, "wss://example.org/chat");
    if (socket.hasError)
        return report(socket.error);
    auto sent = socket.value.sendText("hello");
    auto got = socket.value.receiveMessage(maximum: 1 << 20);
    if (!got.hasError)
        writeln(got.value.text);
    cast(void) socket.value.close();
})(sched);
```

Everything is `@safe nothrow @nogc`. Errors are values.

`sparkles:websocket` is the protocol below it, without I/O, for both roles. The
server on the event loop is [planned](../../specs/http/PLAN.md#s12-websocket).

## Pages

| Page                                               | For                                                                |
| -------------------------------------------------- | ------------------------------------------------------------------ |
| [Talk to a server](./how-to/talk-to-a-server.md)   | sending and receiving at once, long messages, silence, the goodbye |
| [Specification](../../specs/websocket/SPEC.md)     | the contract, with every limit                                     |
| [`sparkles:http`](../http/how-to/make-requests.md) | times, trust and addresses, which the HTTP client decides          |

[`talk.d`](../../../libs/websocket-event-horizon/examples/talk.d) is a complete
program. A larger one is the terminal's [Rex client](../rex/index.md).
