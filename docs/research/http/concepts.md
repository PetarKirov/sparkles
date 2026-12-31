# Shared Concepts: the HTTP Vocabulary

The terms the pages of this survey use, defined once, each with the question it raises for a library that performs no hidden I/O, allocates within bounds, and runs on completions.

**Last reviewed:** December 30, 2026

> **Scope.** This page defines; it does not compare. Who does what is in the [comparison](./comparison.md). Event-loop terms (reactor, proactor, completion, provided buffers) are defined in the [async I/O tree](../async-io/primitives.md).

---

## Semantics versus wire format {#semantics-versus-wire-format}

[RFC 9110][r9110] defines what a request means: methods, status codes, fields, content, conditions. [RFC 9112][r9112] defines how HTTP/1.1 writes it as text, and [RFC 9113][r9113] how HTTP/2 writes it as binary frames. The split dates from 2022; the documents before it tied the semantics to HTTP/1.1.

A message is a **control data** part (method, scheme, authority and path; or a status), a **field section** (headers), **content**, and optionally a [trailer section](#trailers). Both versions carry the same message, so a library can have one message type and two codecs. Two things do not carry over. HTTP/1.1 has connection-level fields (`Connection`, `Transfer-Encoding`, `Upgrade`) that HTTP/2 forbids, and HTTP/2 can cancel one exchange without closing the connection.

**Why it matters here.** Rules checked in one place protect both versions. HAProxy's [HTX](./haproxy.md) shows the gain and the condition: a violation accepted by one codec becomes an injection in the other.

## Message framing {#message-framing}

**Framing** decides where a message ends. HTTP/1.1 has several ways, and [RFC 9112 §6.3][r9112-63] orders them:

| Order | Condition                                          | Body                                                      |
| ----- | -------------------------------------------------- | --------------------------------------------------------- |
| 1     | Response to `HEAD`; status 1xx, 204, 304           | none                                                      |
| 2     | 2xx response to `CONNECT`                          | none; the connection is a tunnel                          |
| 3     | `Transfer-Encoding` and `Content-Length` together  | the coding wins, and it "ought to be handled as an error" |
| 4     | `Transfer-Encoding`, `chunked` is the final coding | chunks until the zero chunk                               |
| 4     | `Transfer-Encoding`, `chunked` is not final        | response: until close; request: error                     |
| 5     | Invalid `Content-Length`                           | error                                                     |
| 6     | Valid `Content-Length`                             | that many octets                                          |
| 7     | Request with neither                               | none                                                      |
| 8     | Response with neither                              | until the connection closes                               |

The client must know the request method to frame the response. A request can never be framed by close, so "until close" is a value only one role may produce.

The **chunked** coding sends the size of each piece in hexadecimal, with optional extensions, and ends with a zero-size chunk and trailers. HTTP/2 needs none of this: every frame has a length and the last one a flag.

**Why it matters here.** The table is a pure function of role, method, status and fields. Every smuggling bug in this survey is a deviation from it.

## Request smuggling {#request-smuggling}

Two programs on one path disagree about framing. The bytes in dispute are the body of one request to the first program and a new request to the second. An attacker who controls them can put a request into another user's connection. The classes are named by what each side trusts (CL.TE, TE.CL, TE.TE, CL.0, 0.CL); [security](./security.md#desynchronisation) lists them with cases.

The mirror image, **response desynchronisation**, matters to a client: a surplus or early response on a reused connection is delivered to the next request.

**Why it matters here.** A server alone cannot be smuggled through, but it can be the second program. Refusing is always safer than repairing.

## Persistent connections and pipelining {#persistent-connections-and-pipelining}

An HTTP/1.1 connection stays open after a response unless one side says `Connection: close` ([RFC 9112 §9.3][r9112-93]). One exchange occupies it at a time.

**Pipelining** sends several requests without waiting. Responses come back in order, so one slow response delays all behind it, and after a failure the client does not know which requests ran. Servers must support it. Clients rarely use it, except in benchmarks, where it multiplies the published numbers ([benchmarks](./benchmarks.md#what-the-plaintext-test-measures)).

**Why it matters here.** A server must keep the bytes that follow a request, and not read them as a body. The current server discards them ([baseline](./sparkles-baseline.md)).

## Upgrade and CONNECT {#upgrade-and-connect}

Both turn an HTTP connection into something else. `Upgrade` with a 101 response switches the protocol of the connection; WebSocket uses it. `CONNECT` asks a proxy for a tunnel to a host and port; after a 2xx response the connection carries opaque bytes. HTTP/2 has no `Upgrade`; its `CONNECT` tunnels through one stream, and extended CONNECT ([RFC 8441][r8441]) carries WebSocket.

**Why it matters here.** The parser must stop at an exact byte and return the remainder untouched.

## HTTP/2 frames and streams {#http2-frames-and-streams}

HTTP/2 divides a connection into **frames** of 9 octets of header plus payload. Each belongs to a **stream**, which carries one exchange. Streams are numbered (odd for the client), interleave freely, and are never reused. `HEADERS` and `CONTINUATION` carry fields, `DATA` carries content, `RST_STREAM` cancels one stream, `GOAWAY` ends the connection, `SETTINGS` announces limits.

An error belongs either to a stream or to the connection ([RFC 9113 §5.4][r9113-54]). The distinction is part of the contract: treating a stream error as a connection error kills unrelated requests, and the reverse leaves shared state corrupt.

`SETTINGS_MAX_CONCURRENT_STREAMS` bounds open streams, not work. A stream that is opened and reset at once leaves the count while its handler still runs. That gap is **Rapid Reset**; making the server do the reset is **MadeYouReset** ([security](./security.md#exhaustion-over-http-2)).

## Flow control {#flow-control}

The receiver grants credit, in octets of `DATA`, per stream and for the connection. The sender stops at zero; `WINDOW_UPDATE` grants more ([RFC 9113 §5.2][r9113-52]). Header frames are not subject to it.

Three consequences. The advertised window is a promise of memory. Data that is received and thrown away still consumed connection credit and must be paid back. And one stream that nobody reads can block all others if the connection window is not larger than a stream's.

## HPACK {#hpack}

HTTP/2's header compression ([RFC 7541][r7541]): a static table of 61 common fields, a **dynamic table** both sides update in step, and a Huffman code. A field can be one octet that refers to an entry.

The dynamic table is state shared by all streams, so every header block must be decoded, in order, even for a stream that is refused. The ratio of output to input is unbounded in principle, so limits must count what comes out. See [HPACK](./hpack.md).

## Stream priority {#stream-priority}

Which stream's data goes first when several are ready. RFC 7540 had a tree of weighted dependencies; [RFC 9113][r9113] deprecates it. [RFC 9218][r9218] replaces it with an urgency from 0 to 7 and an incremental flag, sent as a header field or a `PRIORITY_UPDATE` frame.

**Why it matters here.** Eight lists replace a tree that attackers could grow.

## Connection coalescing {#connection-coalescing}

Using one HTTP/2 connection for several origins when its certificate covers them all and they resolve to the same address ([RFC 9113 §9.1.1][r9113-911]). A server that does not agree answers 421. It saves handshakes for browsers, and it turns a certificate check into a routing decision.

## ALPN {#alpn}

**Application-Layer Protocol Negotiation** ([RFC 7301][r7301]): the client lists protocols in the TLS ClientHello (`h2`, `http/1.1`) and the server picks one, without an extra round trip. Without TLS, HTTP/2 is used with **prior knowledge** only; the `h2c` upgrade is obsolete.

## Sans-I/O {#sans-io}

A protocol implementation that never reads, writes, sleeps or asks for the time. Bytes, clock readings and closures go in; bytes to send, events and deadlines come out. A **driver** connects it to sockets.

Readiness and completion runtimes, tests and fuzzers can then share one implementation. The variants differ in who owns the input, how output leaves, who drives, and where time lives; [sans-I/O cores](./sans-io.md) compares eight.

## Backpressure {#backpressure}

A slow consumer must slow the producer. In HTTP/1.1 this means not receiving, so the TCP window closes. In HTTP/2 it means not returning flow-control credit for that stream while still reading the connection. The opposite is an unbounded queue.

**Why it matters here.** With fibers, not calling `recv` is backpressure. A multishot receive takes that away and needs its own bound.

## Connection pool {#connection-pool}

Idle connections kept for later requests. The **pool key** must contain everything that changes who the peer is or what was verified: scheme, host, port, proxy, TLS policy, client identity, address filter. A missing component lets one request use another's identity, which is 31 of the 258 [curl advisories](./curl.md#advisory-classification).

Three separate decisions: whether a connection may enter the pool (the exchange ended cleanly), whether it may leave (nothing arrived meanwhile), and whether a failure may be retried ([replay](#replay-and-retry)).

## Happy Eyeballs {#happy-eyeballs}

Racing addresses with staggered starts, so that a broken IPv6 path costs a quarter of a second and not a timeout. [RFC 8305][r8305] is version 2; version 3 is a draft that declares the winner after the TLS handshake. See [name resolution](./name-resolution.md#happy-eyeballs).

## Graceful shutdown {#graceful-shutdown}

Ending a connection without losing work. HTTP/1.1 answers the current request with `Connection: close`, then closes in stages so that unread input does not cause a reset ([kernel I/O](./kernel-io.md#closing-without-losing-the-response)). HTTP/2 sends `GOAWAY` twice: first with the highest stream number as a warning, then, a round trip later, with the last stream it will process ([RFC 9113 §6.8][r9113-68]). Everything above that number is known to be unprocessed.

## Safe and idempotent methods {#safe-and-idempotent-methods}

A **safe** method asks for no change: `GET`, `HEAD`, `OPTIONS`, `TRACE`, and `QUERY` ([RFC 10008][r10008]). An **idempotent** method has the same intended effect once or many times: the safe ones plus `PUT` and `DELETE` ([RFC 9110 §9.2][r9110-92]). `POST` and `PATCH` are neither. The classes state intent; a server may violate them.

## Replay and retry {#replay-and-retry}

A request may be sent again automatically for one of two reasons:

1. **It was certainly not processed.** Nothing was written; the stream is above a `GOAWAY` limit; the peer answered `REFUSED_STREAM`. Any method qualifies.
2. **Repeating is harmless.** The method is [idempotent](#safe-and-idempotent-methods), or the caller says so.

The case that is neither is common: a server closes an idle connection while the client writes to it. The client cannot know whether the request was read. The body must also be **replayable**: a stream that was consumed cannot be sent again.

**Why it matters here.** The layer that sees the failure knows what was sent. The error value should carry that fact.

## Coordinated omission {#coordinated-omission}

A measuring error. A load generator that waits for each answer stops sending while the server is stalled, so the stall counts as one slow request and not as all those that would have arrived. The cure is to send on a schedule and measure from the scheduled time ([benchmarks](./benchmarks.md#closed-and-open-loops)).

## Trailers {#trailers}

Fields sent after the content, in the last chunk or in a final `HEADERS` frame ([RFC 9110 §6.5][r9110-65]). They carry facts known only at the end: checksums, gRPC status. A recipient must not merge them into the headers unless the field's definition allows it, since a trailer that overrides framing, routing or authentication would arrive after those decisions were made.

---

## Sources

The RFCs linked in the text. Behaviour of implementations is cited on their own pages.

<!-- References -->

[r10008]: https://www.rfc-editor.org/rfc/rfc10008
[r7301]: https://www.rfc-editor.org/rfc/rfc7301
[r7541]: https://www.rfc-editor.org/rfc/rfc7541
[r8305]: https://www.rfc-editor.org/rfc/rfc8305
[r8441]: https://www.rfc-editor.org/rfc/rfc8441
[r9110-65]: https://www.rfc-editor.org/rfc/rfc9110#section-6.5
[r9110-92]: https://www.rfc-editor.org/rfc/rfc9110#section-9.2
[r9110]: https://www.rfc-editor.org/rfc/rfc9110
[r9112-63]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[r9112-93]: https://www.rfc-editor.org/rfc/rfc9112#section-9.3
[r9112]: https://www.rfc-editor.org/rfc/rfc9112
[r9113-52]: https://www.rfc-editor.org/rfc/rfc9113#section-5.2
[r9113-54]: https://www.rfc-editor.org/rfc/rfc9113#section-5.4
[r9113-68]: https://www.rfc-editor.org/rfc/rfc9113#section-6.8
[r9113-911]: https://www.rfc-editor.org/rfc/rfc9113#section-9.1.1
[r9113]: https://www.rfc-editor.org/rfc/rfc9113
[r9218]: https://www.rfc-editor.org/rfc/rfc9218
