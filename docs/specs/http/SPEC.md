---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — Specification

## Abstract

Two libraries let Sparkles programs speak HTTP/1.1, HTTP/2 and HTTP/3, as client
and as server. `sparkles:http` holds the protocol and performs no I/O: bytes go
in, events and bytes come out. `sparkles:http-event-horizon` holds a client and a
server on the Sparkles event loop. The client offers pooled connections,
deadlines, careful retries and streaming bodies. It follows no redirect unless
asked, and sends a credential only to the origin it was given for. The server
runs one function per request and can serve files. Both always reject a message
whose length is ambiguous, work without the garbage collector, request no new
memory when a workload runs again, and state how much memory one connection can
take.

## Introduction

HTTP is the protocol a program meets first when it leaves its machine: to fetch
a package, call an API, or show a directory in a browser. Its messages look
simple, but three wire formats carry the same meaning in very different ways.
Many programs in this repository want an HTTP client, some of them on Android,
and a few want to serve files or a small interface.

The difficulty is not in the common case. Two parties that disagree about where
a message ends let an attacker insert a request between them. A peer can send
one byte per minute, open streams and cancel them, or compress a gigabyte into a
kilobyte. A pooled connection may be dead, or worse, hold bytes of an earlier
exchange (one request and its response). The [research
catalog](../../research/http/index.md) groups the published flaws of established
libraries by cause: lenient framing, limits counted too late, requests that are
cheap to send and expensive to handle, connection state forwarded by proxies,
and protections that are off by default.

The design answers with one separation and one habit. The separation is between
protocol and I/O. A [protocol engine](../../glossary.md#protocol-engine) is a
value that takes received bytes, commands and the time, and returns events and
bytes to send. It is the same code under a real network, a simulated one and a
fuzzer. The habit is that every quantity a peer controls has a limit in one
table, checked before memory is spent, with a default that suits most programs.
Above the engines, requests and responses have one form for all three versions,
and the [client](./client.md) and [server](./server.md) turn engines into
ordinary sequential code on fibers.

The library is a client and an origin server, which answers requests itself. It
is not a proxy, though the client can use one. It has no cookie jar and no cache,
because what to keep and for whom is policy of the program. WebSocket is another
protocol after its first message and has [a library of its
own](../websocket/SPEC.md), to which this one [hands a connection
over](./http1.md#_5-handing-the-connection-over). The library does not follow a browser's
lenient URL rules, because two readings of one URL are how requests reach the
wrong host. Server push, HTTP/2 priorities and the upgrade from clear text are
left out: browsers or the standards have given them up. TLS belongs to
[`sparkles:tls`](../tls/SPEC.md), sockets, name resolution and simulation to
[event-horizon's networking](../event-horizon/networking.md), QUIC to
[`sparkles:quic`](../quic/SPEC.md), whose listening side, which HTTP/3 in the
server needs, has [a slice of its own](./PLAN.md#s11-http-3-in-the-server), and
the command-line file server to [its own specification](../http-server/SPEC.md).

Read [section 2](#_2-the-contract-at-a-glance) for the invariants, [section
3](#_3-packages) for the packages, [section 4](#_4-threat-model) for who is
trusted, and sections 5 to 8 for what holds everywhere, including [the table of
limits](#_7-limits). The topic pages hold the rest: [messages](./messages.md)
defines requests, responses, URLs and origins; [HTTP/1.1](./http1.md),
[HTTP/2](./http2.md) and [HTTP/3](./http3.md) the engines;
[client](./client.md), [server](./server.md) and [file serving](./files.md) what
runs on the loop. [PLAN.md](./PLAN.md) orders delivery,
[testing.md](./testing.md) names every check and holds the evidence, and
[decisions.md](./decisions.md) records the choices and open questions.

## 1. Terminology

HTTP's own terms are used as in [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110).
The terms this specification coins or narrows are in the
[glossary](../../glossary.md):

<GlossaryList owner="sparkles:http" />

_Refuse_ means: on the server, answer with the named status where one is given
and close the connection; on the client, fail the exchange and close the
connection. An _error of the caller_ is a use that the types cannot exclude and
the operation reports as an error before any byte is sent.

## 2. The contract at a glance

_Illustrative. The names are those of the topic pages._

```d
withHttpClient!((ref client) {
    auto got = client.get("https://example.org/packages.json");
    if (got.hasError)
        return report(got.error);             // what failed, where, and whether
                                              // the server may have acted on it
    if (got.value.status != 200)
        return reportStatus(got.value.status);
    for (;;)
    {
        auto piece = got.value.read();        // valid until the next read
        if (piece.hasError)
            return report(piece.error);       // includes "ended too early"
        if (piece.value.length == 0)
            break;
        consume(piece.value);
    }
})(exec, env);                                // every connection is closed here
```

1. **Engines do no I/O and read no clock.** Time and bytes are arguments.
2. **There is one way to frame a message, and no switch to relax it.** An
   ambiguous length ends the connection.
3. **Client and server are different types.** Which rules apply is known at
   compile time.
4. **Every limit is checked before the memory is used,** and every limit has a
   test.
5. **Useless input is limited.** A legal but useless frame takes a token from the
   connection's [misbehaviour budget](../../glossary.md#misbehaviour-budget), and
   at zero the connection closes.
6. **A connection is reused only after proof** that both messages ended and no
   byte is left over.
7. **The client contacts only what it was asked to contact.** It uses no redirect,
   no credential for another origin, no cookie and no proxy from the environment
   unless the program asks.
8. **A failure says whether the server may have processed the request.**
9. **A response that ended early is an error,** never a short body.
10. **No garbage collector, no allocation once [warm](../../glossary.md#warm),
    and a computed memory bound per connection.**

## 3. Packages

An arrow points from a package to the package it depends on.

```text
apps/http-server ──► sparkles:http-event-horizon ──► sparkles:http ──► sparkles:base
                       │          │                                       ▲
                       │          └──► sparkles:tls-event-horizon         │
                       │                 │     └──► sparkles:tls ─────────┤
                       ▼                 ▼                                │
   sparkles:quic-event-horizon ──► sparkles:event-horizon ────────────────┤
                       └──► sparkles:quic ────────────────────────────────┘
```

`sparkles:content-coding` stands alone on `sparkles:base`. A program that decodes
depends on it and gives its decoder to the client, which only knows the decoder's
interface.

<a id="hx1-pure-core"></a>
**HX1: Pure core.** `sparkles:http` holds messages, URLs, the three engines,
the caller-independent client rules and their limits. It **must** depend on
`sparkles:base` alone, and build and pass its tests without the event loop, a
TLS library, a QUIC library or a compression library.

<a id="hx2-owners"></a>
**HX2: Owners.** `sparkles:http-event-horizon` owns fibers, pools, deadlines,
the client, the server and file serving. `sparkles:content-coding` owns
decompression. The HTTP/3 engine depends on the interface that
[`sparkles:quic`](../quic/SPEC.md) defines, stated in the core as a trait and
not as an import.

<a id="hx3-attributes"></a>
**HX3: Attributes.** Every public operation of these packages **must** be
`@safe nothrow @nogc`, and the engines' operations also `pure`, except where
the caller supplies code (a handler, a hook, a body source), whose attributes
are inferred.

## 4. Threat model

**Attacker-controlled.** Every byte, its timing and its order, from the peer on
either side, including a server that a client chose to contact. Names in URLs
that come from outside the program, the addresses they resolve to, and the
targets of redirects. Header values that a program copies from its own input.

**Trusted.** The program's configuration, the operating system's trust decision
for certificates, and the code that supplies bodies and handles requests. A
configured proxy is trusted to forward, not with the content of `https`.

**Forbidden effects.**

- A request or response is attributed to the wrong exchange, or bytes of one
  message are read as another.
- A credential is sent to an origin it was not given for.
- A connection is opened to an address that the program's filter refuses.
- Memory, open connections or running handlers exceed the configured bounds.
- One peer stops the service of another by anything but the bandwidth it uses.

**Not defended.** Traffic volume beyond the capacity of the machine, traffic
analysis, and a program that reads an unbounded body into memory with a limit
it chose too large.

## 5. Engines

These rules hold for the engines of all versions. The topic pages define their
inputs and events.

<a id="hx4-inputs"></a>
**HX4: Explicit inputs.** An engine **must** change state only through its
operations. Received bytes, the end of the transport and how it ended, commands
of the program, the count of bytes sent, and the current time are inputs.
There are no callbacks.

<a id="hx5-received-bytes"></a>
**HX5: Received bytes.** `receive(bytes)` **must** return how many bytes it
consumed and at most one event. A slice of body data in an event **may** point
into the given bytes and is valid until the next operation on the engine. The
caller keeps unconsumed bytes and presents them again, with later ones behind
them. The engine copies whatever must live longer.

<a id="hx6-pending-output"></a>
**HX6: Pending output.** `pending()` **must** return the bytes to send as at
most 16 slices, and `sent(n)` removes the first `n` of them. Until `sent`
covers a slice, its bytes **must not** change or move. A send that was cut short
or cancelled is therefore a smaller `n` and not an error of the engine.

<a id="hx7-time"></a>
**HX7: Time.** Operations that depend on time take a monotonic instant.
`nextDeadline()` returns the next instant at which the engine wants
`advance(now)`. An instant before the last one given counts as that last one.

<a id="hx8-split-invariance"></a>
**HX8: Independence of splitting.** For the same bytes, the sequence of events,
with neighbouring body data joined, **must not** depend on how the bytes were
divided among calls. The number of bytes the engine examines **must** be linear
in the number received, whatever the division.

<a id="hx9-terminal-errors"></a>
**HX9: Terminal errors.** After a framing error the engine **must** return the
same error for all later input, and produce only the output that the protocol
prescribes for closing. It never looks for a place to resume.

<a id="hx10-no-assertion"></a>
**HX10: No assertion on input.** No input from the peer **may** cause an
assertion failure, an integer overflow, an index out of bounds, or a wait for
more bytes when the message is complete.

## 6. Memory

<a id="hx11-no-gc"></a>
**HX11: No garbage collector.** No operation of these packages **may** allocate
from the garbage collector.

<a id="hx12-warm"></a>
**HX12: Nothing once warm.** After a workload has run once, running it again
with the same concurrency and message sizes **must** request no memory from the
allocator. This covers these packages and the event loop's network path. The
TLS library and a decompressor's own use are measured and reported apart: blocks
above 1 MiB, such as the windows of brotli and zstd, go back to the allocator at once.

<a id="hx13-bound"></a>
**HX13: Bound per connection.** `maxConnectionMemory(limits)` **must** compute,
from the limits alone, the largest amount of memory that one connection can make
these packages hold, for each role and version. The measured amount **must not**
exceed it under any input. The bound is the sum of: heads in both directions and
trailers, for the largest number of exchanges; body bytes received and not yet
read; the receive buffer; file data read ahead; bytes kept until they are
acknowledged; reserved replies; the compression tables; and the requests of a chain of
redirects that a client remembers. It does not include
the TLS library, the stacks of fibers, whose number is also bounded, what a
handler or caller allocates, and a decompressor, which has [a bound of its
own](./client.md#hc35-decoding-memory) per response that the program holds open.

<a id="hx14-exhaustion"></a>
**HX14: Exhaustion.** When memory is refused, the exchange that needed it fails
with `outOfMemory`. Other exchanges, and the connection where the protocol
allows, **must** continue.

<a id="hx15-allocator"></a>
**HX15: One pool per loop.** All memory comes from a pool that belongs to the
loop and draws on an allocator the caller may choose. Freed blocks return to
the pool; blocks unused for 60 s return to the allocator.

## 7. Limits

<a id="hx16-one-table"></a>
**HX16: One table.** Every limit **must** be a field of `ServerLimits` or
`ClientLimits` with the default below. A value outside its range is an error when
the configuration is created. A count is at least 1 and a time between 1 ms and
24 h. HL1 is at least 4 KiB, HL6 at least twice HL5, HL12 from 0 to 64 KiB, HL20
from 1 KiB, HL29 from HL20, and HL5 × HL20 + HL29 + 64 KiB at most
2<sup>31</sup>−1. No row can be made unlimited; `off` and `none` exist only where
the table shows them. Every row has a test that stays within the limit by one,
reaches it, and exceeds it by one.

<a id="hx17-entrance"></a>
**HX17: Counted at the entrance.** A limit **must** be checked before the
memory is taken or the copy is made, and on the size a peer declared as soon as
it is known. A declared size **must not** cause an allocation by itself.

| Row  | Limit                                                                 | Server                      | Client                            | When exceeded                                      |
| ---- | --------------------------------------------------------------------- | --------------------------- | --------------------------------- | -------------------------------------------------- |
| HL1  | Head: start-line and fields after decoding, 32 bytes per field        | 32 KiB                      | 64 KiB                            | server 431, client error                           |
| HL2  | Fields in a head                                                      | 128                         | 256                               | as HL1                                             |
| HL3  | Time to receive a head                                                | 30 s                        | 30 s                              | [HV4](./server.md#hv4-slow-peers), client error    |
| HL4  | Handlers running per connection                                       | as HL5                      | —                                 | stream waits                                       |
| HL5  | Concurrent streams per connection                                     | 100                         | 100, or the server's less         | server refuses the stream, client waits            |
| HL6  | [Misbehaviour budget](../../glossary.md#misbehaviour-budget)          | 200                         | 200                               | close                                              |
| HL7  | A stream without any credit from the peer                             | 30 s                        | HL13                              | reset the stream                                   |
| HL8  | `CONTINUATION` frames in one field block                              | 8                           | 8                                 | close                                              |
| HL9  | Encoded field block                                                   | as HL1                      | as HL1                            | close                                              |
| HL10 | Replies waiting to be sent                                            | 64                          | 64                                | close                                              |
| HL11 | Entries in one `SETTINGS` frame                                       | 32                          | 32                                | close                                              |
| HL12 | Dynamic table for field compression, each direction                   | 4,096 bytes                 | 4,096 bytes                       | close                                              |
| HL13 | Time without progress on a body, each direction                       | 30 s                        | 30 s                              | reset the stream, or close                         |
| HL14 | Slowest body, measured from its 5th second                            | 240 bytes/s                 | off                               | reset the stream, or close                         |
| HL15 | Length of one chunk line                                              | 256 bytes                   | 256 bytes                         | refuse                                             |
| HL16 | Chunk framing beyond 16 bytes per chunk and twice the data            | 16 KiB                      | 16 KiB                            | refuse                                             |
| HL17 | Trailers                                                              | 8 KiB, 32 fields            | 8 KiB, 32 fields                  | refuse                                             |
| HL18 | Digits and value of `Content-Length`                                  | 19 digits, 2<sup>63</sup>−1 | same                              | refuse                                             |
| HL19 | Interim responses before the final one                                | —                           | 8, sharing HL1                    | client error                                       |
| HL20 | Receive window that every stream has                                  | 16 KiB                      | 64 KiB                            | peer must stop; more is a protocol error           |
| HL21 | Idle connection                                                       | 75 s                        | 60 s                              | close                                              |
| HL22 | Unread body drained so that a connection can be reused                | 64 KiB, 2 s                 | 64 KiB, 2 s                       | close                                              |
| HL23 | Open connections                                                      | 4,096                       | 256, of which 32 per origin       | [HV2](./server.md#hv2-accept-limits), client waits |
| HL24 | Requests waiting for a connection or a stream                         | —                           | 1,024                             | fail at once                                       |
| HL25 | TLS handshakes in progress, and time for one                          | 256, 10 s                   | —, within the connect time        | [HV2](./server.md#hv2-accept-limits), close        |
| HL26 | Decoded body                                                          | not offered                 | required argument                 | client error                                       |
| HL27 | Redirects followed                                                    | —                           | none; 10 when enabled, 50 at most | the last response, with the reason                 |
| HL28 | Request body                                                          | the handler's argument      | —                                 | 413                                                |
| HL29 | Larger receive windows: of one stream, and all beyond HL20 together   | 256 KiB, 1 MiB              | 1 MiB, 4 MiB                      | the stream keeps HL20                              |
| HL30 | Connections, and handshakes in progress, of one peer address          | 1,024, 64                   | —                                 | the new one is closed                              |
| HL31 | File data read ahead, per connection                                  | 1 MiB                       | —                                 | reading waits                                      |
| HL32 | Receive buffer of a connection                                        | 32 KiB                      | 32 KiB                            | reading waits                                      |
| HL33 | HTTP/3: copies kept until acknowledged, per stream and per connection | 256 KiB, 4 MiB              | 256 KiB, 4 MiB                    | writing waits                                      |

HL1 and HL2 also bound the heads that a program builds. HL3 on the client starts
when the request has been sent. HL13 and HL14 run only while this side waits for
the peer: credit is open to it, or bytes for it are pending. They stand still
while the program does not read, write or supply its body. While a request's body
is being sent, progress in either direction counts for both. HL30 counts an IPv6
peer by its /64 network. A connection is idle while no exchange is in progress on
it, whatever other frames arrive. Every deadline is absolute: receiving a byte
does not extend HL3. HL13 is the exception by definition, and HL14 is what bounds
a peer that satisfies HL13 with one byte at a time. The client leaves HL14 off
because a server may legitimately stay nearly silent for a long time.

The reasons for the values, and what other implementations use, are in the
[security research](../../research/http/security.md#limits-and-defaults). Rows
HL20, HL23 to HL25 and HL29 to HL33 are local choices, recorded in
[HTTP-D13](./decisions.md#http-d13-windows-and-connection-counts).

## 8. Errors

<a id="hx18-error-value"></a>
**HX18: Error value.** Every failure **must** be an `HttpError`: a `kind`, the
phase in which it happened, whether the request was
[processed](../../glossary.md#processed), the underlying error of the transport
or of TLS if there was one, and for a protocol violation the rule that was
broken as a static text. An error of kind `proxy` also has the status that the proxy
answered. It holds no URL, field or body content. Since the core knows
neither transport nor TLS, the client returns a `ClientError`, which is an `HttpError`
with the two underlying errors beside it.

| Kind                  | Meaning                                                                        |
| --------------------- | ------------------------------------------------------------------------------ |
| `invalidRequest`      | an error of the caller: URL, method, field or body length                      |
| `resolve`, `connect`  | no address, or no connection that could be used                                |
| `tls`                 | the handshake or the certificate failed                                        |
| `proxy`               | the proxy refused or answered wrongly                                          |
| `protocol`            | the peer broke the protocol                                                    |
| `limit`               | a row of the table was exceeded; the row is named                              |
| `truncated`           | the message ended before its length, or the connection before a response began |
| `reset`               | the peer reset the stream or the connection; its code is given                 |
| `timeout`             | a deadline passed; the row or phase is named                                   |
| `cancelled`           | the caller's scope was cancelled                                               |
| `body`                | the caller's body source failed or gave the wrong length                       |
| `decoding`            | compressed data was invalid or uses a coding that was not offered              |
| `busy`, `outOfMemory` | HL24 was reached, or memory was refused                                        |

<a id="hx19-processed"></a>
**HX19: Processed or not.** `processed` **must** be `no` only when the protocol
proves that the server did not act on the request: no byte of the request was
accepted by the socket (below TLS) or the QUIC connection, or the server said so
([H2S7](./http2.md#h2s7-unprocessed-streams)). It is `yes` when a final status
was received, and `unknown` otherwise.
