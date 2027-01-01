# Talk to a server

These recipes use `sparkles:websocket-event-horizon` inside the block of a
client of [`sparkles:http`](../../http/how-to/make-requests.md).

```d
import sparkles.http.client;
import sparkles.websocket.client;
```

## Connect

```d
static immutable protocols = ["chat.v2", "chat.v1"];
WebSocketOptions options = {protocols: protocols};
auto socket = connectWebSocket(client, "wss://example.org/chat", options);
```

`protocols` names what the two sides speak on top of WebSocket, best first, and
`socket.value.protocol` is the index of the server's choice. A server that chooses
none is refused, unless `protocolOptional` is set. `fields` adds fields such as
`Authorization` to the request, and `unixSocket` names the file of a local service.

`socket.error.kind` says why it failed: `refused` with the `status` of a server that
answered otherwise, `badAnswer`, or `noConnection` with the reason in `cause`.

## Receive while sending

One fiber receives, and any fiber may send meanwhile:

```d
cast(void) withScope!((ref sc) {
    sc.spawn(() {
        foreach (line; lines)
            if (socket.value.sendText(line).hasError)
                return;
    });
    for (;;)
    {
        auto got = socket.value.receiveMessage(maximum: 1 << 20);
        if (got.hasError)
            break;                              // the conversation is over
        show(got.value.data);                   // valid until the next receive
    }
})(sched);
```

Keep a fiber receiving, even when you only send: receiving is also what answers
the server's pings and notices its goodbye.

`sendText` and `sendBinary` return when the message is handed to the system. When
the server does not read, they wait, and after 30 seconds the connection is given
up. A message whose sending is cancelled before its first byte was sent is not sent at
all. One that is cancelled later ends the conversation, because the server could not
make sense of half a message.

## Receive a message of any length

`receiveMessage` ends the conversation when a message is longer than `maximum`. Use
`receive` to take messages piece by piece:

```d
auto part = socket.value.receive();
final switch (part.value.part)
{
    case WebSocketPart.begin: /* a message of `part.value.type` */ break;
    case WebSocketPart.data:  /* some of its bytes, in `part.value.data` */ break;
    case WebSocketPart.end:   /* it is complete */ break;
}
```

## Wait for a limited time

Receive in a scope with a deadline. Nothing is lost when it passes, and the next
receive goes on where this one stopped:

```d
cast(void) withDeadline!((ref sc) {
    auto got = socket.value.receiveMessage(maximum: 1 << 20);
    // …
})(sched, 5.seconds);
```

## Notice that the server is gone

After 30 seconds of silence the library asks the server for a sign of life, and
after 30 more it gives up. `options.limits.silence` changes the time.

## Say goodbye

```d
auto closed = socket.value.close();
```

It tells the server, and waits for its answer for at most a second. `closeCode` and
`closeReason` are what the server said. A socket that is only dropped closes its
connection without a word.
