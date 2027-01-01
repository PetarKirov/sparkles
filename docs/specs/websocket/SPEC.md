---
status: accepted
owner: sparkles:websocket
reviewed: 2027-01-01
---

# `sparkles:websocket` — Specification

## Abstract

`sparkles:websocket` lets a Sparkles program exchange messages in both directions
with a server or a client over WebSocket, the protocol that web services use when
either side may speak at any time. It has a protocol engine that performs no I/O,
and an adapter that runs it on the connections of the Sparkles HTTP library. A
program reads a message in pieces of bounded memory or whole up to a size it
chooses, learns in which of three ways the conversation ended, and is told when a
silent peer is gone. It never uses the garbage collector.

## Introduction

HTTP answers questions. A terminal session, a chat or a stream of events needs the
other direction too: the server speaks when it has something to say. WebSocket
([RFC 6455](https://www.rfc-editor.org/rfc/rfc6455)) begins as an HTTP/1.1 request
and then uses the connection for messages, each sent as one or more _frames_, small
units with a type and a length.

The frames are simple, and the difficulties are at the edges. Bytes of the first
frame may arrive together with the end of the HTTP answer. A message may be split
into pieces without limit, with other frames between them. A text must be valid
UTF-8 across those pieces. A connection can die without a sign, because intermediaries
drop quiet connections and tell nobody. And a browser lets any web page open a
WebSocket to any server, with the visitor's cookies, so a server that does not ask
where the page came from can be used against its own visitors.

This library keeps the shape of the [HTTP engines](../http/SPEC.md#_5-engines). The
[engine](../../glossary.md#protocol-engine) is a value: it takes received bytes and
commands, and returns events and bytes to send. The adapter owns fibers and time. The
handshake uses the HTTP library, which hands over a connection [at the exact
byte](../http/http1.md#h1u4-exact-end) at which WebSocket begins, so TLS, proxies,
redirects and address filters work as for any request and are not written twice.

Compression is out of scope ([WS-D2](#_8-decisions)), and so is WebSocket over HTTP/2
and HTTP/3, which begins differently. What the messages mean is the program's matter;
the library carries the name of the application protocol that both sides agreed on.

[Section 1](#_1-the-contract-at-a-glance) gives the contract at a glance. Section 2
specifies the packages, section 3 the handshake, section 4 frames and messages,
section 5 the end of a conversation, and section 6 the adapter. [Section
7](#_7-verification) names the check for each requirement, and section 8 records the
decisions. Delivery is [slice S12 of the HTTP plan](../http/PLAN.md#s12-websocket).

## 1. The contract at a glance

_Illustrative; the names are those of this page._

```d
auto socket = connectWebSocket(client, "wss://example.org/events",
    WebSocketOptions(protocols: ["events.v1"]));
if (socket.hasError)
    return report(socket.error);     // no connection, a refusal with its status, a bad answer
socket.value.sendText(`{"subscribe": "builds"}`);
for (;;)
{
    auto message = socket.value.receiveMessage(maximum: 64 * 1024);
    if (message.hasError)
        break;                       // closed, truncated or failed: section 5
    handle(message.value);
}
```

1. **The engine performs no I/O, reads no clock and asks for no randomness.** All three
   are inputs.
2. **Memory is bounded by the program's choice,** not by the length a peer announces.
3. **Three endings are distinct:** the peer said goodbye, the transport ended without
   it, the protocol was violated.
4. **A server decides whom it accepts.** There is no default that accepts every web page.
5. **One fiber may send while another receives.**

## 2. Packages

<a id="wsp1-packages"></a>
**WSP1: Packages.** `sparkles:websocket` holds the handshake's rules, the engine for
both roles and its limits. It **must** depend on `sparkles:base` alone.
`sparkles:websocket-event-horizon` holds the adapter and depends on
`sparkles:http-event-horizon`.

<a id="wsp2-attributes"></a>
**WSP2: Attributes and memory.** Every public operation **must** be
`@safe nothrow @nogc`, except where the caller supplies code, and never allocate from
the garbage collector. After a workload has run once, running it again **must** request
no memory from the allocator.

<a id="wsp3-engine-rules"></a>
**WSP3: Rules of an engine.** [HX4 to HX10](../http/SPEC.md#_5-engines) hold for this
engine: explicit inputs, at most one event per call, output that does not move until it
is sent, independence of splitting, terminal errors, and no assertion on input.

## 3. The handshake

<a id="wsh1-request"></a>
**WSH1: The client's request.** The client **must** send `Sec-WebSocket-Version: 13`, a
`Sec-WebSocket-Key` made of 16 bytes from the system's secure random source, new for
each attempt, and the protocols the program names, in its order. It offers no
extension. `ws` and `wss` URLs stand for `http` and `https` in everything else.

<a id="wsh2-answer"></a>
**WSH2: The server's answer.** The client **must** fail the connection when the answer
to an accepted [upgrade](../http/client.md#hc39-upgrade) has a missing, repeated or wrong
`Sec-WebSocket-Accept`, names a protocol that was not offered or more than one, or
names an extension. When protocols were offered and the server chose none, it
**must** fail too, unless the option `protocolOptional` is set. A response
that is no upgrade is an error that holds its status.

_Rationale:_ RFC 6455 lets a client continue without an agreed protocol. A program that
names one is about to speak it, and the two sides would misread each other.

<a id="wsh3-server"></a>
**WSH3: The server's checks.** The server **must** answer 426 with
`Sec-WebSocket-Version: 13` to another version, and 400 to a request whose key is
missing, repeated or not the base64 form of 16 bytes. It chooses at most one of the
offered protocols, through a function of the program, and accepts no extension.

<a id="wsh4-origin"></a>
**WSH4: Origin.** Accepting **must** take a function that decides about the `Origin`
field, which may be absent, and answer 403 when it says no. No default exists. Two are
provided: one allows a list of origins, and one allows the request's own host. Both
allow a request without the field, because programs other than browsers send none.

_Rationale:_ Browsers send cookies with a WebSocket handshake and do not apply the
rules that protect other requests between sites. The field is the only sign.

## 4. Frames and messages

<a id="wsf1-refused"></a>
**WSF1: Refused frames.** The engine **must** fail the connection with code 1002 for: a
reserved bit; an unknown type; a control frame that is split or longer than 125 bytes; a
length that is not in its shortest form or has its highest bit set; a masked frame from
a server; an unmasked frame from a client; a continuation of nothing; and a new message
inside an unfinished one.

<a id="wsf2-events"></a>
**WSF2: Events.** For one message the engine **must** report, in this order: its
beginning with its type, any number of slices, and its end. Control frames between the
frames of a message **must** be reported or answered between its slices. The engine
unmasks a slice in the memory it was received into.

<a id="wsf3-utf8"></a>
**WSF3: Text.** The engine **must** check that a text message is UTF-8, across slices
and frames, and fail with code 1007 not later than at the end of the frame that holds the
first wrong byte. A slice that ends inside a character is reported as received. Text that
the program sends is checked too, and invalid text is an error of the caller.

<a id="wsf4-masks"></a>
**WSF4: Masks.** Each frame that a client sends **must** be masked with four bytes that
were used for no other frame and come from the system's secure random source. The random
bytes are an input of the engine. Without them it sends nothing and says that it waits
for them.

_Rationale:_ The mask stops a hostile page from choosing the bytes on the wire and so
from making an old proxy take them for HTTP. A mask that can be predicted does not.

<a id="wsf5-pings"></a>
**WSF5: Pings.** The engine **must** answer a ping with its payload, between two frames
of a message that is being sent. When several pings wait for an answer, only the latest
is answered. The space for the answer is part of the connection.

<a id="wsf6-limits"></a>
**WSF6: Limits.** These limits **must** hold. A length that a frame announces is checked
before any memory is taken for it, and causes no allocation by itself.

| Row  | Limit                                                                                                                                                | Default          | When exceeded        |
| ---- | ---------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------- | -------------------- |
| WSL1 | Message read whole                                                                                                                                   | an argument      | close with code 1009 |
| WSL2 | Message read in pieces                                                                                                                               | none             | close with code 1009 |
| WSL3 | [Misbehaviour budget](../../glossary.md#misbehaviour-budget): one per ping, unasked pong and frame of less than 16 bytes that does not end a message | 1,000 per minute | close with code 1008 |
| WSL4 | Receive buffer                                                                                                                                       | 16 KiB           | reading waits        |
| WSL5 | Largest frame sent; longer messages are split                                                                                                        | 16 KiB           | —                    |
| WSL6 | Time without room for a frame that waits to be sent                                                                                                  | 30 s             | fail                 |

## 5. The end

<a id="wsc1-closing"></a>
**WSC1: Closing.** `close(code, reason)` **must** send one close frame, after which nothing
else is sent, and wait at most 1 s for the peer's. It fails as `truncated` when none comes. Data that arrives meanwhile is
dropped. A side that receives a close frame first **must** answer with one, unless it
has sent its own. Then the server closes the transport, and the client waits for that
within the same second and closes it itself after. A code that may not be sent, and a
reason longer than 123 bytes or not UTF-8, are errors of the caller.

<a id="wsc2-codes"></a>
**WSC2: Codes.** A received code **must** be one of 1000 to 1003, 1007 to 1014, or 3000 to
4999; any other, and a payload of one byte, is a violation with code 1002. A close
frame without a code is reported as such, and not as a code.

<a id="wsc3-three-endings"></a>
**WSC3: Three endings.** Receiving **must** end with exactly one of these results, and
repeat it afterwards:

| Result      | Meaning                                                                               |
| ----------- | ------------------------------------------------------------------------------------- |
| `closed`    | the peer's close frame arrived; its code and reason are given                         |
| `truncated` | the transport ended, in order or not, without a close frame; a message may be cut off |
| `failed`    | the peer violated the protocol or a limit; the code that was sent to it is given      |

_Rationale:_ A program that keeps a subscription alive reconnects after the second, may
stop after the first, and must not repeat the third in a loop.

## 6. On the event loop

<a id="wsa1-client"></a>
**WSA1: Client.** `connectWebSocket` **must** go through the
[upgrade](../http/client.md#hc39-upgrade) of an HTTP client that the caller supplies.
The client's address filter, proxy, trust and connect time apply to it.

<a id="wsa2-server"></a>
**WSA2: Server.** `acceptWebSocket(exchange, origins, options)` **must** work inside a
[handler](../http/server.md#hv15-upgrade), and return the socket or the refusal it has
sent.

<a id="wsa3-two-fibers"></a>
**WSA3: Two fibers.** One fiber **may** receive while another sends. A ping is
answered while the receiver runs, also when a sender is parked in the middle of a long
message. Two fibers that send **must** each have their message go out whole, in the
order in which they asked. Two that receive are an error of the caller.

<a id="wsa4-reading"></a>
**WSA4: Reading.** `receive()` **must** return the next event, whose slice is valid until
the next call. `receiveMessage(maximum)` requires a maximum and returns a whole message,
valid as long. The memory in which it was put together belongs to the connection and is
kept for the next message.

<a id="wsa5-liveness"></a>
**WSA5: A silent peer.** When nothing arrived for 30 s, the adapter **must** send a
ping, and end the connection as `truncated` when nothing arrives in the next 30 s either.
The time is an option and can be switched off. It runs only while a fiber receives,
because only then would an answer be read.

<a id="wsa6-cancellation"></a>
**WSA6: Cancellation.** A cancelled receive **must** lose nothing: the next one
continues. A send that was cancelled before a byte of its message had left **must** leave
the conversation as it was. One that was cancelled later **must** end the
connection, because the peer could not read what follows. When the socket is dropped
without `close`, the transport is closed at once.

## 7. Verification

Four sources of expected results exist. The [Autobahn test
suite](https://github.com/crossbario/autobahn-testsuite), written by others, plays both
roles over loopback in about 300 cases without compression. Tables made by hand from RFC
6455 cover what it does not send. The simulated network gives exact times. A fuzzer
drives the engine with random frames and random splitting. Two instances of this engine
talking to each other prove nothing about the protocol, and count only for the adapter.

| Requirement  | Check that falsifies it                                                                                                                                                                                           |
| ------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| WSP1, WSP2   | `dub describe` names `sparkles:base` alone; a compile test calls each operation from an attributed function; an allocator that counts sees nothing in the second of two equal runs                                |
| WSP3         | every Autobahn case of at most 1 KiB, recorded and replayed whole, one byte at a time, and at each two-part split, with the same events; the fuzzer                                                               |
| WSH1, WSH2   | the RFC's own key and answer; answers that lack, repeat or change each field; two attempts have different keys; the first frame in the same segment as the 101                                                    |
| WSH3, WSH4   | versions 8 and 14; keys of 15 and 17 bytes; an origin that differs in scheme, host or port, `null`, and none; a compile test: accepting without a function for origins does not compile                           |
| WSF1, WSF2   | Autobahn sections 1 to 5; each row of WSF1 alone, for both roles; lengths 125, 126, 65,535 and 65,536 in every form                                                                                               |
| WSF3         | Autobahn section 6; a character cut at each of its bytes by a slice, by a frame, and by a ping between two frames                                                                                                 |
| WSF4         | the masks of 10,000 frames of all types are the bytes that were supplied, each used once                                                                                                                          |
| WSF5         | Autobahn section 2; ten pings to a side that cannot send get one answer; a ping during a message of 1 MiB to a slow reader                                                                                        |
| WSF6         | each limit reached and exceeded by one; an announced length of 2<sup>62</sup> followed by silence; 10,000 empty frames; a stream of 1,000 small ordinary messages per second is not refused                       |
| WSC1 to WSC3 | Autobahn section 7; the transport ends after each byte of a message and of the closing handshake; both sides close at once; a peer that never answers, with the exact virtual time; every code from 0 to 5000     |
| WSA1 to WSA4 | a proxy, a private address that the filter refuses, TLS; two senders and a receiver over links with segments of 1 to 17 bytes; the shared scenarios on loopback                                                   |
| WSA5, WSA6   | virtual time: silence, one byte every 29 s, a pong only; [the cancellation sweep](../http/testing.md#_2-the-cancellation-sweep) over a conversation, after which the next receive gets the next byte or an ending |

The engine and the client are implemented, and the server's side of the adapter is not. The names
that begin with `socket.` are tests in `libs/websocket-event-horizon/test/socket_test.d`.

| Requirements       | Status                                                   | Evidence                                                                                                                                                                                                                                                                 |
| ------------------ | -------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| WSP1 to WSP3       | implemented                                              | `engine.attributes`, `engine.fuzz`, `socket.memory`, `socket.loopback`, `autobahn.replay` with 239 cases in `libs/websocket/test/vectors/autobahn.txt`                                                                                                                   |
| WSH1, WSH2         | implemented                                              | `handshake.acceptFor.rfc6455`, `handshake.checkAnswer`, `socket.connect`, `socket.connect.errors`, `random.fillSecureRandom`                                                                                                                                             |
| WSH3, WSH4         | the rules are implemented; the answers are the adapter's | `handshake.checkRequest`, `handshake.origins`                                                                                                                                                                                                                            |
| WSF1 to WSF6       | implemented                                              | `engine.receive.rfc6455`, `engine.receive.refused`, `engine.receive.lengths`, `engine.receive.text`, `engine.pings`, `engine.limits`, `engine.send.masks`, `engine.bothRoles`, `socket.receiveMessage.maximum`, `socket.pingsPerMinute`, `socket.pings`, `socket.noRoom` |
| WSC1 to WSC3       | implemented for the client                               | `engine.close`, `engine.receive.close`, `engine.transportEnded.everywhere`, `socket.close`, `socket.failed`                                                                                                                                                              |
| WSA1, WSA3 to WSA6 | implemented for the client; not: a proxy                 | `socket.connect`, `socket.receive`, `socket.twoSenders`, `socket.loopback`, `socket.silence`, `socket.cancelledEverywhere`, `socket.dropped`, `engine.takeBack`                                                                                                          |
| WSA2               | not started                                              | —                                                                                                                                                                                                                                                                        |

`libs/websocket/tools/autobahn.d` is the program that the Autobahn suite tests. On January 1, 2027
version 25.10.1 of the suite ran its 301 cases without compression against each role. It found 298
right in each, and three are for information only: what a side does with a large message after
a close frame, and with the codes 5000 and 65535. The replay leaves out the cases of more
than 1 KiB, which are the same frames with longer contents. On the same day the client on the event
loop, `libs/websocket-event-horizon/tools/autobahn.d`, gave the same result.

The terminal's [Rex client](../terminal/rex.md#8-transports-and-android-trx10) is the first
program on this library.

## 8. Decisions

**WS-D1: A library of its own (accepted).** Frames, limits and deadlines have nothing in common
with HTTP's, and programs that need HTTP rarely need both. The [hand-over of a
connection](../http/decisions.md#http-d20-a-101-hands-the-connection-over-accepted) is the only
seam.

**WS-D2: No compression (accepted).** The extension
[RFC 7692](https://www.rfc-editor.org/rfc/rfc7692) keeps up to 32 KiB of history for each
direction of each connection, lets a small frame grow to any size, and reveals secrets that
are compressed together with chosen text. A program with large repetitive messages can
compress them itself. Revisit when a server that matters requires it.

**WS-D3: HTTP/1.1 only (accepted).** WebSocket over HTTP/2
([RFC 8441](https://www.rfc-editor.org/rfc/rfc8441)) saves connections to one origin. No
program here opens many.

**WS-D4: The server must name the origins it accepts (accepted).** The alternative, accepting
all and documenting the danger, is what most libraries did first and what later became
their advisories.

**WS-D5: Pings by default (accepted).** Home routers and proxies commonly forget connections that
are quiet for a few minutes, and the side that only listens would wait for ever. The cost is a
packet of some 80 bytes each 30 s on quiet connections, which a program on battery can change.
