---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — Decisions

Each record states the question, the choice and its cost, and what would reopen it. The
repository's owner accepted them in December 2026: most in the design discussion, D12 to
D15 and D19 with the finished specification. The evidence is in the
[research catalog](../../research/http/index.md).

## Decisions

### HTTP-D1: Our own protocol code (accepted)

**Choice:** HTTP/1.1, HTTP/2, both field compressions and HTTP/3 are written in D.
nghttp2 and nghttp3 are used by tests, as oracles. **Alternative:** bind them. They are
C with callbacks, allocate as they like, and would put the limits of this specification
outside its reach. **Cost:** the most attacked code is ours, and needs the fuzzing and
differential tests that [testing.md](./testing.md) demands.

### HTTP-D2: A core without I/O (accepted)

**Choice:** `sparkles:http` is pure, and `sparkles:http-event-horizon` runs it.
**Alternative:** one package written directly on fibers, with less code between the
socket and the parser. It could be tested only through a network, simulated or not, and
fuzzed only with one. **Cost:** a driver per version, which is where the remaining errors
gather, so the drivers have checks of their own.

### HTTP-D3: Different engines, one form of message (accepted)

HTTP/1.1 is a cycle and HTTP/2 and HTTP/3 multiplex. One interface for all engines would
carry streams through HTTP/1.1 or hide them in HTTP/2. They share the rules of
[section 5](./SPEC.md#_5-engines) and the values of [messages](./messages.md), and differ
in their operations.

### HTTP-D4: The memory promise (accepted)

**Choice:** no garbage collector, no allocation once warm, a computed bound per
connection. The memory of the TLS library is reported apart. **Alternative:** promise no
allocation at all, which would mean fixed storage for the largest head of every
connection.

### HTTP-D5: One pool per loop (accepted)

A pool shared by threads needs a lock and moves connections between loops, which a
completion ring does not allow. The interface leaves room for a second, shared level.
**Reopen** when a program with many loops and few requests per origin exists.

### HTTP-D6: A slice until the next read (accepted)

Body data is lent and not counted by reference. The compiler catches a slice that is
stored; a debug build makes the rest visible. **Alternative:** reference-counted pieces,
which cost an atomic or a lock-in to one thread, and let one small slice keep a large
buffer.

### HTTP-D7: A bare line feed in response heads (accepted)

The client accepts it in the head of a response and nowhere else; the server never does,
and there is no option. Real servers send it, and no later reader interprets a response
again. A proxy built on the client would have to refuse it, and there is none.

### HTTP-D8: What is repeated (accepted)

An unprocessed request of any method, and an idempotent one after a dead reused
connection, `PUT` and `DELETE` included as RFC 9110 permits. Repetition after a status is
opt-in. **Alternative:** Go does not repeat `PUT` and `DELETE`; the difference surprises
people in both directions, and the RFC decided it.

### HTTP-D9: Defaults that do nothing (accepted)

Redirects, decoding, proxies from the environment, retries after a status, cookies and
caches are off or absent. The applications of this repository call
`proxyFromEnvironment()` themselves, because a command-line user expects it.

### HTTP-D10: Closing when the budget is empty (accepted)

**Alternative:** slow the connection down, as H2O does. That keeps clumsy peers working
and needs a timer and a policy. **Cost:** behind a proxy that shares one connection among
its users, one of them can end it for all. The budget is twice the number of streams,
because a browser that leaves a page cancels all of them at once. An event costs only when
no ordinary peer produces it in numbers.

### HTTP-D11: Only the static table when sending (accepted)

The encoder has no state, so an error in it cannot desynchronize a connection, and secrets
cannot be guessed through compression. **Cost:** about 115 bytes per request in the
measured corpus. **Reopen** with a workload in which that matters.

### HTTP-D12: Decompression in a package of its own (accepted)

`sparkles:content-coding` binds zlib, brotli and zstd behind one bounded interface. Then a
program that does not decode links none of them, the core stays pure, and other programs
can use it. **Alternative:** a build configuration of the HTTP packages, which every
dependent package would have to repeat.

### HTTP-D13: Windows and connection counts {#http-d13-windows-and-connection-counts}

**Status:** accepted. HL29 gives four streams of a client 1 MiB each, enough for 80 Mbit/s
at a round trip of 100 ms, and HL20 gives every other one 64 KiB. HL23 allows 32
connections per origin, between a browser's six and the absence of a limit in Go, because
a program that speaks HTTP/1.1 to one service needs more than a browser. HL30 keeps one
address from taking all places; a server behind a proxy sees one address and raises it to
HL23. **Decided by** measurements in slices S3 and S5; the numbers are defaults and may
change with them.

### HTTP-D14: Waiting for the first handshake (accepted)

[HC16](./client.md#hc16-first-contact) costs an HTTP/1.1 origin one handshake of delay for
the second and later requests of a cold burst. The alternative opens a connection per
request, to find that one would have been enough.

### HTTP-D15: A small window for every stream, larger ones from a shared part (accepted)

See [H2W1](./http2.md#h2w1-receive-window). Unread bytes stay bounded and a body that
nobody reads stops no other stream. **Alternatives:** give the connection's credit back
only when the program has read, which bounds memory too but lets four parked bodies stop
the connection; or give it back at once with large windows for all, which makes the bound
100 MiB. **Cost:** when more than four large bodies arrive at once, the others are limited
to 64 KiB per round trip.

### HTTP-D16: HTTP/3 last, and by request (accepted)

It comes after HTTP/2, on ngtcp2 first, with early data as its last step. It stays opt-in
until measurements show that it does not make our programs slower. Discovery comes later
and for the same host only.

### HTTP-D17: No name for "allow anything" in a filter (accepted)

The client has no address filter by default. It is a library for tools that contact local
services as often as public ones. A program that fetches URLs given by others must choose
`publicAddressesOnly`, and the documentation of the client says so first.

### HTTP-D18: The old server is replaced (accepted)

`sparkles:http-legacy`, which had the name `sparkles:http` before this specification, is a
small HTTP/1.1 server. It stays until the new server passes its checks, then its users move and it is deleted.
There is no compatibility layer.

### HTTP-D19: A default `User-Agent` (accepted)

The client sends `sparkles-http`, without a version or a system. RFC 9110 asks for the
field, and some public services refuse requests without it. **Alternative:** send none,
which tells the server less and makes the first request of a new program to such a service
fail.

### HTTP-D20: A 101 hands the connection over (accepted)

The client and the server can give a connection to another protocol after status 101. The
first consumer is [`sparkles:websocket`](../websocket/SPEC.md). Before, a 101 was always an
error, and a program that needed WebSocket had to write its own HTTP request, TLS and proxy
code. **Rejected:** WebSocket inside this library, because its frames, limits and deadlines
have nothing in common with HTTP's. HTTP/2 has another way to begin a WebSocket
([RFC 8441](https://www.rfc-editor.org/rfc/rfc8441)); it is left for a program that
needs many of them to one origin.

### HTTP-D21: A Unix-domain socket is a route (accepted)

The program names the path [beside the URL](./client.md#hc40-unix), as it names a proxy. The
first consumer is the terminal's Rex client, whose local server listens on a file.
**Rejected:** a URL scheme such as `http+unix:`, which no standard defines and which would
let a URL from outside choose a local service. The address filter does not apply, because
the path comes from the program and never from a URL.

## Open questions

### HTTP-Q1: Is a field count of 128 enough for browsers? {#http-q1-field-count}

HTTP/2 lets a browser split its cookies into fields. **Affects** HL2 on the server.
**Decided** by counting real requests in the server slice.

### HTTP-Q2: Internationalized host names {#http-q2-internationalized-host-names}

The client accepts only the ASCII form. Converting needs tables of several hundred
kilobytes and a policy for look-alikes. **Affects** [HU2](./messages.md#hu2-host).
**Decided** when a program takes URLs typed by people.

### HTTP-Q3: Repairs in `Location` {#http-q3-repairs-in-location}

Browsers accept spaces and backslashes there. How often servers send them is not known.
**Affects** [HU5](./messages.md#hu5-references). **Decided** by a corpus; until then such a
redirect is not followed, and the response says why.

### HTTP-Q4: The kernel's QUIC {#http-q4-kernel-quic}

**Affects** [QD4](../quic/SPEC.md#_7-decisions). **Decided** by a run on Linux 7.5.
