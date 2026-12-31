# Comparison & Synthesis

What the surveyed HTTP implementations agree on, where they still disagree, and what separates `sparkles:http` from them. This is the page the specification draws on.

**Last reviewed:** December 30, 2026

> **How to read this page.** Every cell summarises a deep-dive, where the claim is cited to a source line. Where the two disagree, the deep-dive is right. "Recommended" is this survey's judgement and marks the input to a design decision, not the decision.

---

## At a glance

| System                         | Role               | I/O model                     | Protocol core                            | HTTP/2                      | HPACK encoder          | Scheduling              |
| ------------------------------ | ------------------ | ----------------------------- | ---------------------------------------- | --------------------------- | ---------------------- | ----------------------- |
| [nginx](./nginx.md)            | server, proxy      | readiness, process per core   | Resumable, tied to the connection        | own                         | static only            | RFC 9218                |
| [H2O](./h2o.md)                | server, proxy      | readiness, loop per thread    | Parser is sans-I/O, the rest is not      | own                         | dynamic, 32 entries    | RFC 7540 weights        |
| [HAProxy](./haproxy.md)        | proxy              | readiness, loop per thread    | Parser and conversion are free of I/O    | own                         | static only            | round robin             |
| [Envoy](./envoy.md)            | proxy              | readiness, loop per thread    | Codec with callbacks                     | nghttp2, or oghttp2 by flag | dynamic, 4 KiB         | none                    |
| [Pingora](./pingora.md)        | proxy library      | readiness, async tasks        | Tied to I/O                              | `h2` crate                  | that of `h2`           | that of `h2`            |
| [hyper](./hyper.md)            | client and server  | readiness traits, any runtime | HTTP/1 tied to polling; `h2` likewise    | `h2` crate                  | dynamic, at most 4 KiB | round robin             |
| [curl](./curl.md)              | client             | readiness state machine       | None                                     | nghttp2                     | that of nghttp2        | that of nghttp2         |
| [nghttp2](./nghttp2.md)        | HTTP/2 library     | none                          | **Sans-I/O**, callbacks; reads the clock | own                         | dynamic, 4 KiB         | RFC 9218                |
| [Go](./go.md)                  | client and server  | goroutines over readiness     | None                                     | own                         | dynamic                | RFC 9218 (server)       |
| [.NET](./dotnet.md)            | client and server  | pipes and tasks               | Parser over pipe memory                  | own, two implementations    | client: static only    | round robin             |
| [Java](./java.md)              | codecs; JDK client | readiness                     | Netty codecs run without sockets         | own, two implementations    | not compared           | Netty: RFC 7540 weights |
| [JavaScript](./javascript.md)  | client and server  | readiness callbacks           | llhttp is **sans-I/O**, callbacks        | nghttp2                     | that of nghttp2        | that of nghttp2         |
| [Sans-I/O cores](./sans-io.md) | libraries          | none                          | **Sans-I/O**, several shapes             | h2 (Python), Mint           | varies                 | varies                  |
| [D packages](./d-landscape.md) | client and server  | fibers, threads, processes    | None public                              | experimental or dormant     | varies                 | —                       |
| **`sparkles:http` today**      | server demo        | **completion, fibers**        | Head parser is a pure function           | none                        | —                      | —                       |

No surveyed client or server is completion-based from the socket to the API. hyper designed its I/O traits to leave room for it and [did not deliver it](./hyper.md#architecture-i-o-boundary). That is why the shape of the engine is a question of its own here, and the parsing rules are not.

---

## Where they agree

Each of these was reached independently by several projects, usually after an incident.

1. **Framing is one ordered decision, and doubt means refusal.** Projects that began lenient, such as [Pingora](./pingora.md) and [Netty](./java.md), later withdrew it. [The table](./http1-parsing.md#how-long-is-the-body) is short.
2. **Bare LF is not a line ending in chunk framing.** picohttpparser, httparse, llhttp, h11, Go and Kestrel [refuse it](./http1-parsing.md#what-the-parsers-do), and nginx has since 1.29.4.
3. **A connection returns to the pool only by proof**: response complete by framing, request sent in full, nothing left over, no `close`.
4. **An idle connection is watched.** Any byte or an end of stream on it means it is finished.
5. **"Not processed" is a separate fact from "failed".** `GOAWAY`, `REFUSED_STREAM` and "nothing was written" permit a retry of any method.
6. **HTTP/2 concurrency must count work, not open streams.** [HAProxy](./haproxy.md), which counted attached work before 2023, was barely touched by Rapid Reset. [Go](./go.md) was, and now bounds the handlers that run.
7. **Limits are counts as well as bytes.** The attacks of 2024 to 2026 were cheap in octets and costly in frames, fields or allocations.
8. **Data thrown away still returns window credit.** Envoy, nghttp2 and the JDK have code for each case; `h2` fixed three leaks of this kind in one release.
9. **The RFC 7540 priority tree should not be built.** Those that still use it kept it from before.
10. **`TCP_NODELAY` is on by default**, in six of seven implementations checked.
11. **Shutdown over HTTP/2 takes two `GOAWAY` frames.** nginx is the exception and sends one.
12. **The parser is no longer the bottleneck.** At a fixed load, a complete implementation costs a few microseconds above the kernel. Correctness and connection reuse are worth more.

---

## Where they differ

### Engine interface

| Shape                                      | Used by                    | For a completion loop with owned buffers                                                                                    |
| ------------------------------------------ | -------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| Callbacks from the parser                  | llhttp, nghttp2, Netty     | Fast; re-entrancy is the leading cause of memory bugs in [Envoy](./envoy.md), [H2O](./h2o.md) and [undici](./javascript.md) |
| Events pulled one by one, input borrowed   | h11, rustls                | Good for HTTP/1.1                                                                                                           |
| `handle(bytes)`, `poll()`, explicit time   | quinn-proto                | Good for HTTP/2                                                                                                             |
| Next operation, with segments to send      | httpun                     | Best output side: short sends and cancellation are ordinary                                                                 |
| Batch of events and a hidden output buffer | h2 (Python), Mint          | Poor: a list per read                                                                                                       |
| Blocking calls, one fiber per connection   | Go, Warp, today's Sparkles | Natural above the engine; not testable without I/O below                                                                    |

**Recommended:** one engine per version, both without I/O and without callbacks, unified one level higher at the request and response. [Details](./sans-io.md#lessons-for-sparkles-http).

### Strictness of HTTP/1.1

| Case                        | Lenient                                                          | Strict                                     | Recommended                                         |
| --------------------------- | ---------------------------------------------------------------- | ------------------------------------------ | --------------------------------------------------- |
| Bare LF in a head           | picohttpparser, httparse, h11, Go, Kestrel, HAProxy, nginx, curl | llhttp                                     | Server refuses; client is an open question          |
| Both framing fields         | h11, Go, Kestrel (then close)                                    | llhttp, Netty                              | Server refuses; client uses chunked and closes      |
| Folded lines                | h11, Go, curl                                                    | httparse, llhttp, Kestrel                  | Server refuses; client repairs, as the RFC requires |
| Chunk extensions            | Most skip them                                                   | Kestrel refuses; llhttp parses the grammar | Skip under a budget                                 |
| Unknown coding in a request | —                                                                | nginx, H2O, hyper                          | Refuse                                              |

Strictness costs no speed: the strict variants in [our experiment](./http1-parsing.md#measured) match or beat the lenient parser. On the client side it costs contact with some old servers, and nobody has published how many.

### Head representation

| Representation                       | Used by         | Consequence                                                    |
| ------------------------------------ | --------------- | -------------------------------------------------------------- |
| Pointers into the receive buffer     | nginx, H2O      | Must be rewritten when the buffer moves; a class of memory bug |
| Counted slices of the receive buffer | hyper, Netty    | No copy; one stored value pins the whole buffer                |
| Offsets into an arena or block       | HAProxy, photon | Survives a move; needs the base for each access                |
| One object or map entry per field    | Go, Envoy       | Convenient; many small fields cost far more memory than octets |
| Generated structure for known fields | Kestrel         | No hashing; a large generated source                           |

**Recommended:** 32-bit offsets into the owned buffer for HTTP/1.1, and into a bounded arena for HTTP/2, behind one accessor.

### Pool

| System     | Key                                          | Order                 | Limit on open connections    | Dial and request                | Shared by threads |
| ---------- | -------------------------------------------- | --------------------- | ---------------------------- | ------------------------------- | ----------------- |
| curl       | Hash of the first hop, then a full predicate | first match           | Optional, per host and total | One dial per transfer           | Optional          |
| hyper-util | Scheme and authority                         | newest first          | none                         | Raced; the loser joins the pool | Yes, one lock     |
| Go         | Proxy, scheme, address, version flag         | newest first          | Optional, per host           | Detached from the request       | Yes, one lock     |
| .NET       | Kind, origin, proxy                          | newest first, no lock | Optional, per host           | Injected; loser kept 5 s        | Yes               |
| JDK        | TLS flag, destination, proxy                 | **oldest first**      | none                         | One per request                 | Yes               |
| Pingora    | All properties that affect trust             | oldest first          | Optional admission           | Immediate, or queued by option  | Yes, sharded      |
| HAProxy    | Server, name, addresses, socket marks        | per-thread lists      | not compared                 | not compared                    | By takeover       |
| nginx      | Address (configuration separates the rest)   | first match           | not compared                 | Immediate                       | No                |

The largest measured gain in this survey is here: Pingora raised reuse for one customer from 87.1% to 99.92% by sharing the pool, and attributes its latency gain to that and not to faster code. The largest measured cost is here too: .NET gained a third in throughput by removing the shared pool's lock.

**Recommended:** every property that affects trust in the key; newest first; dials owned by the pool; one pool per loop with an interface that leaves room for a shared second level.

### Automatic retry on a stale connection

| Rule                                                                                   | Used by    |
| -------------------------------------------------------------------------------------- | ---------- |
| Any method, if the body can be sent again                                              | curl       |
| Any method, if no content was sent                                                     | .NET       |
| Safe methods, or with an `Idempotency-Key`; no body, or one that can be produced again | Go         |
| `GET` and `HEAD`                                                                       | JDK        |
| Only if nothing was written                                                            | hyper-util |

Five clients, five rules, for the most frequent failure of all. RFC 9110 would allow all idempotent methods.

### Reaching a host

| System                     | Address racing                            | Resolver                            | Cache of its own |
| -------------------------- | ----------------------------------------- | ----------------------------------- | ---------------- |
| curl                       | Staggered list, 200 ms                    | `getaddrinfo` on threads, or c-ares | 60 s             |
| Go                         | Two families, 300 ms                      | Own, falling back to libc           | none             |
| hyper-util                 | Two families, 300 ms; staggered by option | `getaddrinfo` on threads            | not compared     |
| Pingora, .NET handler, JDK | none                                      | the platform's                      | not compared     |

**Recommended:** staggered list with the constants of the third draft, `getaddrinfo` once per family on threads of its own. [Reasons](./name-resolution.md#recommendation-candidates).

### HTTP/2 receive windows

| System      | Connection | Stream                          | Memory bound      |
| ----------- | ---------- | ------------------------------- | ----------------- |
| nginx       | 2 GiB − 1  | small                           | Streams × preread |
| HAProxy     | 2 GiB − 1  | From a shared budget of buffers | The budget        |
| Go server   | 1 MiB      | 1 MiB                           | 1 MiB             |
| Go client   | 1 GiB      | 4 MiB                           | Streams × 4 MiB   |
| .NET client | 64 MiB     | 64 KiB, grows to 16 MiB         | 64 MiB            |
| JDK client  | 32 MiB     | 16 MiB                          | 32 MiB            |

**Recommended:** a connection window that equals a configured budget, small stream windows, credit returned when the application has consumed the data. HAProxy's sharing rule is the best one found; measuring the round trip can come later.

### Reaction to misbehaviour

| Approach                             | Used by          | Judgement                                                 |
| ------------------------------------ | ---------------- | --------------------------------------------------------- |
| A counter for each frame type        | Netty, Envoy     | The next variant passes                                   |
| One counter for everything odd       | HAProxy, nghttp2 | Covers unknown variants; HAProxy ships it off             |
| One budget that good requests refill | H2O              | No clock, no rate; H2O delays instead of closing          |
| Bound the work itself                | HAProxy, Go      | Removes the cause for resets; the others are still needed |

**Recommended:** the last two together.

### Time

| System                | Server head         | Server body             | Client connect | Client response     |
| --------------------- | ------------------- | ----------------------- | -------------- | ------------------- |
| nginx                 | 60 s                | 60 s between reads      | 60 s           | 60 s between reads  |
| Kestrel, .NET handler | 30 s                | 240 B/s after 5 s       | none           | none in the handler |
| hyper, reqwest        | 30 s, needs a timer | none                    | none           | none                |
| Go                    | none                | none                    | 30 s           | none                |
| Node.js, undici       | 60 s                | 300 s in total          | 10 s           | 300 s to the head   |
| Envoy                 | none                | none; stream idle 5 min | 5 s            | 15 s for the route  |
| HAProxy               | none                | none                    | none           | none                |

Most clients in the table can still wait for ever by default. With structured concurrency the deadline of the caller's scope reaches every operation, so the remaining question is only what happens when the caller gave none.

### TLS library

One decision has a clear shape: **bind the OpenSSL API with caller-owned buffers**, and treat the library behind it as a build choice. OpenSSL 3.5 has the longest published support; AWS-LC has a ninth to a quarter of the idle memory and less than half the handshake time. rustls has the better interface and a C binding that does not expose it. [Details](./tls.md#recommendation-candidates).

---

## Design axes

| Axis                    | One end                                 | Other end                          | Evidence favours                                                                         |
| ----------------------- | --------------------------------------- | ---------------------------------- | ---------------------------------------------------------------------------------------- |
| Leniency                | Accept and repair (curl, early Pingora) | Refuse (llhttp, Netty)             | Refuse; relax by role, never by a general switch                                         |
| Own or wrapped HTTP/2   | Own codec (Go, Netty, H2O)              | nghttp2 (curl, Envoy, Node.js)     | Open. nghttp2 allocates through hooks, calls back and reads the clock; it is also mature |
| Shared or per-loop pool | One pool (Pingora, Go)                  | Per loop (nginx)                   | Shared for reuse rate; per loop for simplicity. Few hosts and many threads decide it     |
| Configuration           | Hundreds of options (curl, Envoy)       | Few, derived (hyper, `h2`)         | Few; derive secondary limits from primary ones                                           |
| Policy                  | Everything built in (curl, `fetch`)     | None (hyper, Mint)                 | Mechanism in the core, policy as separate layers, all off by default                     |
| HPACK encoder           | Dynamic (nghttp2, Go)                   | Static only (nginx, HAProxy, .NET) | Static first: 222 against 107 octets per block, and no shared state to get wrong         |

---

## Delta to Sparkles

| Capability                   | State of the art                                                 | Sparkles today ([baseline](./sparkles-baseline.md))                                         | Size of the gap                          |
| ---------------------------- | ---------------------------------------------------------------- | ------------------------------------------------------------------------------------------- | ---------------------------------------- |
| HTTP/1.1 request parsing     | Strict, linear, vectorised                                       | Lenient, quadratic; 40 of 48 probes wrong                                                   | Rewrite                                  |
| Response parsing             | Strict framing, request-aware                                    | None                                                                                        | New                                      |
| HTTP/2 and HPACK             | Frame codec, stream store, limits                                | None                                                                                        | New, the largest part                    |
| TLS                          | Library with ALPN and resumption                                 | [Experiment](./tls.md) with a custom BIO                                                    | New package, small, risky in the details |
| QUIC and HTTP/3              | Nine engines, 13,000 to 80,000 lines                             | None; an [experiment](./quic.md#what-the-two-libraries-offer-measured) drives the handshake | New, larger than HTTP/2                  |
| UDP                          | Segmentation and receive offload, pacing                         | One datagram per call, Linux only ([UDP](./udp-io.md))                                      | New verbs on every system                |
| Three systems                | One interface over three kinds of loop                           | Runs on all; [four defects on macOS](./platforms.md#macos-four-defects-in-one-file)         | Small fixes, then IPv6                   |
| Pool, retry                  | See above                                                        | None                                                                                        | New                                      |
| Names, addresses             | Happy Eyeballs                                                   | IPv4 literals                                                                               | New, and changes in event-horizon        |
| Cancellation                 | Mostly retrofitted; a source of pool bugs                        | Structured, already in the loop                                                             | **Ahead**                                |
| Deterministic time and tests | quinn-proto; few others                                          | Virtual clock and scheduler; network double too simple                                      | **Ahead** once `SimNet` is richer        |
| Buffers under completion     | None complete                                                    | Owned buffers returned with the result                                                      | **Ahead**                                |
| Allocation bound             | Arenas and caps on single items; no total found in any deep-dive | Bounded containers exist                                                                    | Opportunity: state and test the number   |
| Backpressure                 | Flags and watermarks                                             | Not calling `recv`                                                                          | **Ahead** for fibers                     |
| Conformance                  | h2spec 118 to 146 of 147                                         | Http11Probe: 80 failures of 206                                                             | Harness and vectors to build             |

The opportunity is the combination of the rows marked "ahead". The failures that fill the 2026 advisory lists of curl, undici, Mint and Envoy are races between cancellation, reuse and shutdown. Structured concurrency makes many of them impossible, and virtual time makes the rest testable.

---

## Open questions

The owner settled the first round on December 30, 2026:

| Question                                    | Decision                                                                           | Evidence                                                     |
| ------------------------------------------- | ---------------------------------------------------------------------------------- | ------------------------------------------------------------ |
| HTTP/2 codec                                | Written in D from the start; nghttp2 as the oracle in tests                        | [nghttp2](./nghttp2.md), [sans-I/O](./sans-io.md)            |
| TLS library                                 | OpenSSL 3.5 by default, AWS-LC by choice at build time, both tested                | [TLS](./tls.md#open-questions)                               |
| Platforms of the first client release       | Linux, macOS and Windows                                                           | [platforms](./platforms.md)                                  |
| Versions                                    | HTTP/1.1, HTTP/2 and HTTP/3                                                        | [HTTP/3](./http3.md)                                         |
| Bare LF in a head                           | The client accepts it in response heads; the server refuses it                     | [parsing](./http1-parsing.md#open-questions)                 |
| Pool                                        | One per loop, behind an interface that leaves room for a shared level              | [Pingora](./pingora.md), [.NET](./dotnet.md)                 |
| Life of a body slice                        | Until the next read, without a reference count                                     | [zero copy](./zero-copy.md#one-interface-for-three-memories) |
| Where names and stream ownership are solved | In `event-horizon`                                                                 | [name resolution](./name-resolution.md#open-questions)       |
| Conformance                                 | The h2spec cases ported to a scripted peer, and the original tool as a cross-check | [conformance suites](./conformance-suites.md#open-questions) |

Still open:

| #   | Question                                                                            | Evidence                                                        |
| --- | ----------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| 1   | Which failures are retried without asking?                                          | [client policy](./client-policy.md#retries-and-replay)          |
| 2   | Which deadlines apply when the caller gives none?                                   | [security](./security.md#limits-and-defaults)                   |
| 3   | At the peer's stream limit: wait, or open another connection?                       | [Java](./java.md), [.NET](./dotnet.md)                          |
| 4   | Is the address filter part of the pool key, or fixed for the client's lifetime?     | [client policy](./client-policy.md#server-side-request-forgery) |
| 5   | Is a static HPACK encoder enough for the first release?                             | [HPACK](./hpack.md#open-questions)                              |
| 6   | At an empty misbehaviour budget: close, or slow down?                               | [security](./security.md#open-questions)                        |
| 7   | QUIC in D from the start, or ngtcp2 behind our interface first?                     | [QUIC implementations](./quic-implementations.md#bind-or-write) |
| 8   | When does the client try HTTP/3 without being told to?                              | [HTTP/3](./http3.md#open-questions)                             |
| 9   | Which symbolic links, listings and addresses does the file server allow by default? | [static files](./static-files.md#defaults-and-their-reasons)    |

---

## Sources

The deep-dives linked in each table. Local measurements are described in [measurements](./measurements/index.md), published ones in [benchmarks](./benchmarks.md).
