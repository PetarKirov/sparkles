# Pingora (Rust)

Cloudflare's proxy framework: its own HTTP/1.1 implementation, the `h2` crate for HTTP/2, and a connection pool shared by all threads, built because the per-process pool of nginx was the bottleneck.

| Field                | Value                                                                                                                                                         |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language             | Rust                                                                                                                                                          |
| License              | Apache-2.0                                                                                                                                                    |
| Repository           | [cloudflare/pingora]                                                                                                                                          |
| Documentation        | [User guide][pg-guide], [`CHANGELOG.md`][pg-cl]                                                                                                               |
| Key authors          | Cloudflare                                                                                                                                                    |
| Reviewed revision    | `cdf55a0f`, December 22, 2026                                                                                                                                 |
| I/O model            | Tokio readiness loop, `async` functions; work-stealing by default, one-loop-per-thread optional                                                               |
| HTTP/1.1 parser      | httparse behind [`pingora-http-parser`][pg-parser], body framing written in-house                                                                             |
| HTTP/2               | `h2` crate, used directly without hyper                                                                                                                       |
| TLS                  | OpenSSL, BoringSSL, s2n-tls, or rustls (marked experimental)                                                                                                  |
| Related in this tree | [hyper and h2](./hyper.md), [nginx](./nginx.md), [Envoy](./envoy.md), [HAProxy](./haproxy.md), [client policy](./client-policy.md), [security](./security.md) |

> [!NOTE]
> **Latest release:** `0.9.0`, September 4, 2026 ([changelog][pg-cl-090]). Line references below are to the reviewed revision, which is later than the release.

---

## Overview

### What it solves

Pingora is the origin-facing side of a CDN: it accepts requests from other proxies, picks an upstream, reuses a connection to it, and streams both ways. The [2022 announcement][blog-build] explains why nginx stopped fitting. nginx pins each connection to one worker process, and the pool of upstream connections belongs to that worker:

> However, the NGINX connection pool is per worker. When a request lands on a certain worker, it can only reuse the connections within that worker. When we add more NGINX workers to scale up, our connection reuse ratio gets worse because the connections are scattered across more isolated pools of all the processes. — [How we built Pingora][blog-build]

The reported results, all from Cloudflare's own production and not reproducible from outside:

| Measure                                   | Reported change                                                             |
| ----------------------------------------- | --------------------------------------------------------------------------- |
| New connections per second, all customers | one third of the old service                                                |
| Reuse ratio, one large customer           | 87.1 % to 99.92 %, which the post states as 160 times fewer new connections |
| Time to first byte                        | 5 ms lower at the median, 80 ms lower at the 95th percentile                |
| CPU and memory, same traffic              | about 70 % and 67 % less                                                    |

The post is explicit about the cause of the latency gain: "This is not because we run code faster." The savings are handshakes that did not happen. The CPU and memory numbers compare Rust with nginx plus Lua, so they do not measure Rust against C.

### Design philosophy

Three choices define it, all stated in the same post:

- **Threads instead of processes**, "in order to share resources, especially connection pools, easily".
- **Work stealing**, which was "required to avoid some classes of performance problems": one expensive request must not delay the others that landed on the same worker.
- **An HTTP library of its own.** hyper was considered and rejected "to maximize the flexibility in how we handle HTTP traffic". The example is status codes from 600 to 999, which servers do send and which hyper at first refused.

The third choice has a second half. By 0.9.0 the framing code cites hyper as its model, and [the advisories below](#eight-advisories-may-2025-to-october-2026) tell how it got there.

---

## How it works

A `Server` runs `Service`s. Each has its own runtime, and each accepted connection is one task. The proxy service calls user hooks in a fixed order, "life of a request" style, modelled on nginx and OpenResty.

```text
downstream conn ──▶ HttpSession (v1 or v2) ──▶ request filters
                                                    │
              ┌───────────── retry loop ────────────┤
              │                                     ▼
              │                              upstream_peer()  ── returns HttpPeer
              │                                     │
              │              TransportConnector: idle pool ▸ admission queue ▸ dial
              │                                     │
              └── error marked retryable ◀── proxy both ways ──▶ response filters
                                                    │
                                   drain or close downstream; release upstream to pool
```

While proxying, two halves run concurrently: one owns the downstream session, the other the upstream one. They exchange typed tasks (header, body, trailer, done, failed) over two [bounded channels of four][pg-tasks]. Reading the downstream body is only polled when there is [room to pass it on][pg-permit], with the comment that otherwise "deadlock could happen if both upstream and downstream are blocked on sending to their corresponding pipes which are both full".

---

## Architecture & I/O boundary

Protocol code is `async` functions over a boxed stream trait object. The parser is a pure function, but framing, buffering, timeouts and I/O are interleaved in one method: [`read_request`][pg-readreq] reads, parses, applies timeouts, and decides about keep-alive. There is no [sans-I/O](./concepts.md#sans-io) core, and tests use mock streams.

What is separated is the direction of variation. `HttpSession` is an enum over HTTP/1, HTTP/2 and custom protocols. Everything above it works in tasks and never sees framing.

### Work stealing or not

The runtime crate offers [two flavours][pg-rt]:

- `Steal` is Tokio's multi-threaded scheduler. It is the [default][pg-conf-default], with one thread per service unless configured.
- `NoSteal` is N single-threaded runtimes. New tasks are placed on a [random one][pg-rt-random].

The module documentation justifies the second: the multi-threaded scheduler "has some overhead due to its more sophisticated work steal scheduling", and the no-steal flavour "is as efficient as the single-threaded runtime while allows the async program to use multiple cores" ([`lib.rs`][pg-rt-doc]). So the project argues for work stealing in the blog and for its absence in the code, and both are right for different loads. Stealing helps when request cost varies widely. Pinning helps when requests are small and uniform.

The important observation for `sparkles:http` is that **the shared pool does not depend on work stealing**. In both flavours the pool belongs to the proxy service and all its threads use it. The reuse numbers came from sharing connections across threads, not from moving tasks between them.

Blocking work is moved off rather than balanced. Connect and TLS handshakes can go to [dedicated thread pools][pg-offload], because a burst of handshakes slows the service, which causes timeouts, "which leads to more connections which snowballs the issue".

---

## HTTP/1.1 parsing & framing

### Heads

[`pingora-http-parser`][pg-parser] is a compatibility layer introduced so that the parser can be swapped; the only backend is httparse. It keeps [256 header slots inline][pg-inline], reparses into a heap array if the configured limit is higher, and defaults to refusing space before the colon and obsolete folding in responses.

The bytes of a head may not exceed [1,048,575][pg-headsize], read into a buffer that starts at 4 KiB.

The leniency that motivated the project survives in places:

- a request whose target contains illegal bytes is [repaired by percent-escaping][pg-uri] and parsed again, instead of being refused;
- a bare LF ends a line, because httparse accepts it; a [comment notes the consequence][pg-lf] for the vectors built from parsed heads;
- an invalid `Content-Length` in an upstream response can be [tolerated per peer][pg-peer-defaults], off by default.

### Framing rules

[`validate_request`][pg-validate] is where the 2026 fixes ended up. In order it:

1. rejects an ambiguous authority: duplicate `Host`, userinfo, or an absolute-form target that disagrees with `Host`. The [check][pg-authority] is documented as stricter than RFC 9112, which lets a proxy silently replace `Host`;
2. reconciles every `Content-Length` value and rejects conflicts;
3. rejects `Transfer-Encoding` on HTTP/1.0;
4. rejects a `Transfer-Encoding` whose last coding is not `chunked`.

When both framing fields are present, `Content-Length` is removed and [keep-alive is switched off][pg-tecl]. A request with neither has [length zero][pg-initbody].

The digit parser and the reconciliation are ports. Their comments say "matching hyper's `from_digits`" and "mirroring the behavior of hyper's `content_length_parse_all`" ([`common.rs`][pg-fromdigits]).

### Chunked bodies

Chunk-size lines are parsed by httparse, then the body reader tracks a [seven-state machine][pg-parsestate]. It [looks for the final CRLF itself][pg-chunk0]. Two limits apply: [8 KiB for a chunk-size line][pg-bodylimits] and 64 KiB for trailers. Trailers are read and discarded, not parsed.

### Upgrade

An upgrade request's body stays an ordinary HTTP body until the response is 101. Only then is the reader [switched to pass-through][pg-upgrade]. The order matters, and it was wrong until 0.8.0.

---

## HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

Framing, HPACK, flow control and scheduling all come from [the h2 crate](./hyper.md). Pingora's own work is around it.

**Server defaults.** [`default_h2_options`][pg-h2opts] sets a 64 KiB header list and 100 concurrent streams. A connection is closed after [32 malformed streams][pg-h2malformed]. The constant exists because each rejection costs work, and valid streams do not reset the count.

**Client windows.** The upstream connector advertises [8 MiB for the stream and the connection][pg-h2win]. The comment is a compact statement of the underlying trade-off: h2 buffers without limit inside the window, so the window is the memory bound, but it also caps the bandwidth-delay product. "8 Mbytes = 80 Mbytes X 100ms, which should be enough for most links."

**Multiplexing is opt-in.** A peer allows [one stream per connection][pg-peer-defaults] unless `max_h2_streams` is raised. With the default, HTTP/2 upstream connections are pooled exactly like HTTP/1 ones. When it is raised, [connections with free slots][pg-h2inuse] are tried before idle ones, "so that we use fewer total connections". The slot count is an atomic that is [incremented first and undone][pg-h2spawn] if it overshoots.

A comment on the in-use pool describes a race the authors chose to keep. A connection is taken out while a stream is opened on it, so a concurrent caller may miss it and dial. The three listed alternatives each cost more in locks or reference counts than the occasional extra connection.

**Priorities** are not implemented, as in h2.

---

## TLS & ALPN

TLS is a build-time choice among four libraries behind one stream trait. [ALPN](./concepts.md#alpn) is a per-peer setting, [HTTP/1.1 only by default][pg-peer-defaults]. After the handshake the connector picks the session type from the negotiated protocol. If an upstream resets a stream with HTTP_1_1_REQUIRED or sends invalid frames, the request is [retried over HTTP/1.1][pg-h2err]. The connector [remembers that preference][pg-prefver] in a map that nothing ever shrinks, which its own TODO admits.

The TLS parameters are part of the pool key, described next. That is the part to copy.

---

## Connection lifecycle

### Pool key

Connections are grouped by [the peer][pg-peerhash]: address, scheme, proxy, server name, client certificate, whether the certificate and host name are verified, alternative name, application group key, HTTP/2 stream limit, TLS curves, and the ALPN class. Everything fixed at handshake time and relevant to trust is included. Window sizes are deliberately left out.

### Pool structure

```text
ConnectionPool
├── pools: concurrent map  hash ─▶ PoolNode
│                                  ├── hot_queue: lock-free ring, 16 entries, FIFO
│                                  └── connections: Mutex<HashMap<id, conn>>   (overflow)
└── lru: 16 shards, each a Mutex<LruCache>, one atomic length, one atomic age counter
```

[`PoolNode`][pg-node] answers most checkouts from the bounded lock-free queue and falls back to a locked map. The queue is [small on purpose][pg-node], since evicting a particular entry from it is linear. The two parts have different orders: the queue gives the oldest entry first, the map gives any entry ("any connection will do"). hyper's legacy pool gives the newest first. Oldest-first keeps all connections warm; newest-first lets the surplus time out. Only the second one shrinks the pool after a burst.

The [LRU across keys][pg-lru] was rebuilt in 0.9.0. Insert and remove take one shard's lock. An atomic stamp gives a total age order, and when the pool is over capacity one caller locks all shards and evicts a small batch, up to 16 entries, so that the next inserts stay on the fast path. Capacity is [128 connections per thread][pg-keepalive], multiplied out into one global number.

Empty nodes are [removed][pg-emptynode]. Without that, a proxy that contacts many hosts leaks one entry for each.

### Noticing that an idle connection died

A pooled connection has a task that [waits on a one-byte read][pg-idlepoll]. The result is one of four: picked up, evicted, timed out, or readable. Readable means closed if the count is zero and a protocol violation otherwise, and either way the connection is dropped. On checkout there is [one more non-blocking read][pg-testreuse]. Data arriving on an idle connection is counted, because it is what a desynchronised peer looks like.

This is a natural fit for a completion loop, where the pending read is one queued operation. The difficulty moves to checkout: the read must be cancelled and its completion observed before the connection can carry a request, or its result must be adopted as the first read of the response.

### What may be reused

An upstream connection returns to the pool only if the response body was complete, [no extra bytes followed it][pg-respect], the response was not delimited by close, no upgrade happened, and it was not an HTTP/1.0 response with `Transfer-Encoding`. The server's `Keep-Alive: timeout` is honoured; its `max` is not yet.

On the downstream side, [`reuse`][pg-reuse] drains the unread request body first. An optional [time limit for that drain][pg-drain] exists and is unset by default. If the connection is closed instead, a TODO notes the missing [lingering close][rfc-96]: closing with unread bytes sends a reset, which can destroy a response the client has not read yet.

Downstream [pipelining](./concepts.md#persistent-connections-and-pipelining) is [off by default][pg-pipelining]. A client that sends a second request early gets its first response, then a close.

### Admission: the thundering dial

By default a request that finds no idle connection dials, without waiting for a release. [Connection admission][pg-admission], which is opt-in and not mentioned in the 0.9.0 changelog, replaces that with a queue:

- Waiters queue first in, first out per pool key. A released connection goes to the oldest one.
- A limited number of dials run at once per upstream. A dial is started only if waiters outnumber dials in flight, and it is not cancelled when its requester leaves.
- Failed dials back off exponentially. Refused connections instead count towards a breaker that fails waiters immediately and later sends single probes.

The comments contain an operational insight about FIFO queues: the oldest waiters are the most likely to have lost their client, so a caller should drop out of the queue as soon as its client is gone. Otherwise a slow server spends its connections on requests nobody waits for.

### Retries

Retry safety is a property of the error, [`RetryType`][pg-retrytype]: decided yes or no, or `ReusedOnly`, meaning "retry only if this happened on a reused connection". The loop runs [at most 16 times][pg-maxretries], calls `upstream_peer()` again on each attempt so that the application can fail over, and passes errors through two hooks:

| Phase                         | Hook                                | Default                                                                                  |
| ----------------------------- | ----------------------------------- | ---------------------------------------------------------------------------------------- |
| Before anything was sent      | [`fail_to_connect`][pg-failconnect] | not retried; the application may mark it, and it is always safe to                       |
| After a connection was in use | [`error_while_proxy`][pg-errwhile]  | never for non-idempotent methods or a truncated body buffer; otherwise follows the error |

Which errors carry which mark:

| Error                                                                      | Mark                    |
| -------------------------------------------------------------------------- | ----------------------- |
| HTTP/1: EOF or socket error [while reading the response head][pg-v1eof]    | `ReusedOnly`            |
| HTTP/2: GOAWAY with NO_ERROR, or REFUSED_STREAM, [from the peer][pg-h2err] | retry                   |
| HTTP/2: HTTP_1_1_REQUIRED or invalid frames                                | retry over HTTP/1.1     |
| HTTP/2: socket error                                                       | `ReusedOnly`            |
| TLS errors                                                                 | none, "unsafe to retry" |

The [request body](./concepts.md#replay-and-retry) is copied into a [64 KiB buffer][pg-headsize] while it is sent. If it overflows, the copy is marked truncated and the request can no longer be replayed.

This is broader than hyper, which retries only requests that were never written. It is also a more useful default for a client: the common failure is an idle connection that the server closed just as the request left, and for an [idempotent](./concepts.md#safe-and-idempotent-methods) method that is exactly what RFC 9110 [permits retrying][rfc-922].

### Names and addresses

Pingora does not resolve asynchronously. [`HttpPeer::new`][pg-resolve] takes anything that converts to a socket address and blocks if that needs a lookup. There is no [Happy Eyeballs](./concepts.md#happy-eyeballs): a search of the reviewed source finds no mention. A proxy with configured upstreams can live without both. A general client cannot.

### Timeouts

[`pingora-timeout`][pg-timeout] replaces Tokio's timer for the pattern that dominates a proxy, namely timeouts that are created for every read and almost never fire:

- The timer is created only when the wrapped future [first returns pending][pg-timeout-poll]. An operation that completes at once costs nothing.
- Deadlines are rounded up to 10 ms, and equal deadlines [share one timer][pg-timer-reg] in a per-thread ordered map.
- A [separate thread][pg-timer-clock] wakes every 10 ms and fires what is due in all maps.

The documentation claims 4 ns against 107 ns per call for the immediate case, and [78 ns against 343 ns][pg-timer-bench] for creation. These are the authors' numbers and were not rerun.

The cost is that a shared timer cannot be cancelled. It stays in memory until its deadline, so long timeouts accumulated. Since 0.9.0 anything over [15 minutes][pg-fast-threshold] goes to Tokio instead. The thread is also said to pay off only above roughly 100 timeouts per second, and its locks need special handling [around `fork`][pg-timer-fork].

Defaults are thin. Downstream reads time out after [60 s][pg-srv-defaults]. Downstream writes, body drain, and [every upstream timeout][pg-peer-defaults], connect included, are unset.

### Graceful upgrade and shutdown

Upgrade hands listening sockets to a new process:

1. The new process starts with `--upgrade` and waits on a Unix socket for the listeners.
2. The old one receives SIGQUIT, [sends the descriptors][pg-sendfds] with `SCM_RIGHTS`, retrying [five times at one-second intervals][pg-fdretry], and waits [5 s][pg-close-timeout] for the newcomer to start accepting.
3. It then broadcasts shutdown, sleeps through the [grace period, 5 minutes by default][pg-grace], and gives runtimes another 5 s to exit.

The guarantee is stated in the [guide][pg-graceful]: no connection is refused, and a request that can finish within the grace period is not cut off. The grace period is a plain sleep, so a process with nothing left to do still waits it out.

For HTTP/2, shutdown sends the [two-step GOAWAY][pg-h2drain] and keeps accepting streams until the client has seen it. A TODO records that a single slow client can hold the connection until the process-wide limit. See [graceful shutdown](./concepts.md#graceful-shutdown).

---

## Memory, buffers & backpressure

- Heads are parsed out of one growing buffer. The [header type][pg-case] keeps the received spelling of names next to the canonical map, so the proxy forwards the original case.
- Bodies are read into a [32 KiB buffer][pg-bodylimits] per message and passed on as refcounted slices.
- [Backpressure](./concepts.md#backpressure) is the two four-slot channels: at most four tasks per direction wait between the halves. The socket is not read when the channel is full.
- For HTTP/2 upstreams the bound is the 8 MiB window. For downstream HTTP/2 it is the stream limit times the send buffer inside h2.
- The retry copy adds up to 64 KiB for each request that has a body.

There is no global memory budget and no reaction to memory pressure, in contrast to [Envoy](./envoy.md).

---

## Limits & hardening

### Defaults

| Limit                                  | Default                   | Source                                    |
| -------------------------------------- | ------------------------- | ----------------------------------------- |
| Head bytes                             | 1,048,575                 | [`common.rs`][pg-headsize]                |
| Header fields                          | 256                       | [`lib.rs`][pg-inline]                     |
| Chunk-size line                        | 8 KiB                     | [`body.rs`][pg-bodylimits]                |
| Trailers                               | 64 KiB, discarded         | [`body.rs`][pg-bodylimits]                |
| Retry copy of the request body         | 64 KiB                    | [`common.rs`][pg-headsize]                |
| Downstream read timeout                | 60 s                      | [`server.rs`][pg-srv-defaults]            |
| Upstream connect, read, write timeouts | none                      | [`peer.rs`][pg-peer-defaults]             |
| HTTP/2 header list, server             | 64 KiB                    | [`v2/server.rs`][pg-h2opts]               |
| HTTP/2 concurrent streams, server      | 100                       | [`v2/server.rs`][pg-h2opts]               |
| HTTP/2 malformed streams               | 32 per connection         | [`v2/server.rs`][pg-h2malformed]          |
| Idle upstream connections              | 128 per configured thread | [`configuration/mod.rs`][pg-conf-default] |
| Proxy attempts                         | 16                        | [`configuration/mod.rs`][pg-maxretries]   |

### Eight advisories, May 2025 to October 2026

| Advisory                                          | Fixed in | What went wrong                                                                            | What changed                                                            |
| ------------------------------------------------- | -------- | ------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------- |
| [RUSTSEC-2025-0037][rs-25-0037] (CVE-2025-4366)   | 0.5.0    | a cache hit answered without reading the request body, and the connection was reused       | the body is drained on that path too                                    |
| [RUSTSEC-2025-0070][rs-25-0070] (CVE-2025-8671)   | 0.6.0    | MadeYouReset in the h2 dependency                                                          | newer h2                                                                |
| [RUSTSEC-2026-0033][rs-26-0033] (CVE-2026-2833)   | 0.8.0    | bytes after an `Upgrade` request were passed through before a 101                          | pass-through starts at the 101                                          |
| [RUSTSEC-2026-0034][rs-26-0034] (CVE-2026-2835)   | 0.8.0    | HTTP/1.0 request bodies read until close; only the literal value `chunked` recognised      | request length rules of RFC 9112, refusal of `Transfer-Encoding` on 1.0 |
| [RUSTSEC-2026-0035][rs-26-0035] (CVE-2026-2836)   | 0.8.0    | the default cache key was the path alone, without the host                                 | the default was removed                                                 |
| [RUSTSEC-2026-0389][rs-26-0389] (CVE-2026-105297) | 0.8.1    | h2's own defaults: 16 MiB header lists and unlimited streams                               | 64 KiB and 100                                                          |
| [RUSTSEC-2026-0388][rs-26-0388] (CVE-2026-105298) | 0.9.0    | HTTP/2 `Host` allowed to differ from `:authority`; filters saw one, the upstream the other | 400 on mismatch, duplicate, or userinfo                                 |
| [RUSTSEC-2026-0390][rs-26-0390] (CVE-2026-105299) | 0.9.0    | `Connection: X-Forwarded-For` made the next hop delete a header the proxy had added        | [nominated headers stripped, sensitive nominations refused][pg-policy]  |

**The missing drain (2025).** Every normal path either consumed the request body or refused to reuse the connection. The cache-hit path was added later and [skipped that logic][blog-smug]. The unread body then became the next request. The invariant "a connection is reusable only when its body reader is done" was enforced by callers instead of by the type that holds the connection.

**Three framing errors (2026).** The [post-mortem][blog-oss] is worth reading in full. On the second one it says Pingora's recognition of chunked was "quite barebones (only checking for whether Transfer-Encoding was "chunked")" and calls the cause "a more fundamental misreading of the RFC particularly in terms of response vs. request message framing". Combined with HTTP/1.0, an unrecognised coding fell through to the read-until-close rule, which exists only for responses. It adds that "Parsers such as the ones in nginx and hyper just reject these requests".

**The exhausted default (2026).** Pingora used h2 without hyper's configuration and inherited limits that h2 leaves to its user. One connection sending one-byte references to a nearly empty header could get a process with 2 GiB of memory killed. The advisory notes that `H2Options::default()` still lacks the limits, so an application that builds its own options must start from the helper function.

The 2025 smuggling bug was exploitable on Cloudflare's own free tier. The six advisories of 2026 all say that the CDN was unaffected, for most of them because other proxies in front refuse or normalise such traffic. That is also the explanation: the leniency was safe where the code was written and unsafe where it was published. The authors conclude: "Very few users of the framework should have to deal with the same "wild Internet" that Cloudflare does" ([post][blog-oss]). Stricter behaviour is now the default and the old one is an option.

---

## Performance techniques

- **Avoiding handshakes** is the headline gain. Everything else is small beside it.
- **Lazy, coalesced timers**, as above.
- **Bounded lock-free queue in front of a locked map**, so that a hot upstream does not contend.
- **Batching eviction** with headroom, which amortises the all-shards lock.
- **Merging adjacent tasks.** Each half pulls as many as four waiting tasks and processes them together before writing.
- **Offloading handshakes** to separate threads to protect tail latency.
- **TinyUFO**, the in-memory cache's algorithm, combines [S3-FIFO with TinyLFU admission][pg-tinyufo]. It is outside the scope of an HTTP library.

---

## Lessons for `sparkles:http`

1. **Measure reuse before parser speed.** Pingora's headline latency gain came from connection reuse and none of it from faster code. The client's first performance metric should be new connections per request.
2. **Plan for sharing across loops.** One loop per thread recreates the nginx problem as soon as there are many threads and few requests per host. The pool interface should allow a per-loop first level with a shared second level, even if version one ships only the first. Passing an idle connection to another loop is safe only when no operation is pending on it.
3. **Put every handshake-time property that affects trust into the pool key.**
4. **Tie reuse to the framing state.** The connection should come back from the body reader when, and only when, the message has been fully consumed. In D that can be a move-only handle that the reader releases. The 2025 smuggling bug then has no place to occur.
5. **Separate request and response framing in the type system.** A request length has no "until close" case. Make it impossible to construct.
6. **Keep retry safety in the error value.** `ReusedOnly` is a good idea with a small cost: the layer that sees the failure knows the cause, the layer above knows whether the connection was reused.
7. **Be strict in the package, lenient by option.** Pingora shows the opposite order: leniency first, then breaking changes to withdraw it.
8. **Refuse contradictions instead of resolving them.** `Host` against `:authority`, two lengths, a sensitive `Connection` nomination: each was first resolved in a way that some peer resolved differently.
9. **Skip the timer thread but keep the idea.** A loop-local timer wheel has no locks and can cancel. Creating the timer only when an operation does not complete at once maps to arming it at submission time only if the ring has not already answered.
10. **Bound the dials.** Racing a new connection for every waiter multiplies load on an upstream that is already slow. A queue with a dial window, backoff, and a breaker is worth designing in, along with leaving the queue when the requester is cancelled. Structured cancellation provides the last part.
11. **Treat an idle read as a pool operation.** One pending receive per idle connection detects closure at once. The hand-over on checkout needs a specified order: cancel, wait for the completion, then use.

---

## Strengths

- A pool that is shared, sharded, bounded, and watches its idle connections.
- A retry model that distinguishes what is known about each failure and leaves the choice of upstream to the application.
- Listener hand-over between processes with documented guarantees.
- Public, detailed post-mortems.
- Clear comments about accepted races and missing features.

## Weaknesses

- Protocol logic entangled with I/O, which makes framing paths hard to test exhaustively.
- Framing correctness reached by incident, with the final rules ported from hyper.
- No default upstream timeouts, no asynchronous resolver, no Happy Eyeballs.
- One HTTP/2 stream per upstream connection unless configured.
- Trailers dropped on HTTP/1.

## Key design decisions and trade-offs

| Decision                                       | Rationale                                        | Trade-off                                                           |
| ---------------------------------------------- | ------------------------------------------------ | ------------------------------------------------------------------- |
| Threads sharing one pool                       | reuse no longer falls as cores are added         | locks, atomics, and sockets used by a thread that did not open them |
| Work stealing by default                       | expensive requests do not block cheap ones       | scheduler overhead, which `NoSteal` exists to avoid                 |
| An HTTP/1 stack of its own                     | must accept traffic that strict libraries refuse | re-learned hyper's and nginx's framing lessons through CVEs         |
| h2 without hyper                               | direct control over streams                      | also without hyper's safe defaults                                  |
| Oldest-first hot queue                         | simple lock-free ring; connections stay warm     | surplus connections never age out while traffic continues           |
| Dial immediately on a miss, admission optional | lowest latency when the upstream is healthy      | bursts of dials against a slow upstream                             |
| Shared, uncancellable 10 ms timers             | near-zero cost for timeouts that never fire      | memory held until the deadline; a fallback for long ones            |
| Retry decided by the error plus one hook       | safe default, full control                       | an application that overrides the hook takes over all safety rules  |
| Fixed-length grace period                      | trivial to reason about                          | slow restarts even when idle                                        |

---

## Sources

- Pingora source at `cdf55a0f`: [pool][pg-node], [LRU][pg-lru], [admission][pg-admission], [HTTP/1 server][pg-readreq], [framing helpers][pg-fromdigits], [body reader][pg-parsestate], [HTTP/2 connector][pg-h2spawn], [timers][pg-timer-reg], [runtime][pg-rt]
- [User guide][pg-guide]: [failover][pg-failover], [graceful restart][pg-graceful], [pooling][pg-pooling]
- [`CHANGELOG.md`][pg-cl]
- Cloudflare, [How we built Pingora][blog-build], September 14, 2022
- Cloudflare, [Resolving a request smuggling vulnerability in Pingora][blog-smug], 2025
- Cloudflare, [Fixing request smuggling vulnerabilities in Pingora OSS deployments][blog-oss], March 9, 2026
- [RustSec advisory database][rs-root] at `3231c623`
- [RFC 9112][rfc-96], [RFC 9110][rfc-922]

<!-- References -->

[cloudflare/pingora]: https://github.com/cloudflare/pingora
[pg-guide]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/docs/user_guide/index.md
[pg-failover]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/docs/user_guide/failover.md
[pg-graceful]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/docs/user_guide/graceful.md
[pg-pooling]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/docs/user_guide/pooling.md
[pg-cl]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/CHANGELOG.md
[pg-cl-090]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/CHANGELOG.md?plain=1#L5
[pg-parser]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-http-parser/src/lib.rs#L15-L19
[pg-inline]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-http-parser/src/lib.rs#L27-L31
[pg-tasks]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-proxy/src/lib.rs#L89
[pg-permit]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-proxy/src/proxy_h1.rs#L615-L620
[pg-readreq]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L287-L485
[pg-srv-defaults]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L195-L219
[pg-lf]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L382-L385
[pg-tecl]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L406-L435
[pg-uri]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L443-L470
[pg-validate]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L491-L521
[pg-drain]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L635-L647
[pg-upgrade]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L893-L931
[pg-pipelining]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L1025-L1043
[pg-initbody]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L1150-L1185
[pg-reuse]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/server.rs#L1558-L1584
[pg-respect]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/client.rs#L573-L623
[pg-v1eof]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/client.rs#L414-L443
[pg-headsize]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/common.rs#L28-L31
[pg-fromdigits]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/common.rs#L284-L346
[pg-bodylimits]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/body.rs#L31-L38
[pg-parsestate]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/body.rs#L51-L68
[pg-chunk0]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v1/body.rs#L713-L750
[pg-authority]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/authority.rs#L29-L52
[pg-h2opts]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v2/server.rs#L55-L74
[pg-h2malformed]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v2/server.rs#L59-L63
[pg-h2drain]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v2/server.rs#L98-L131
[pg-h2err]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/protocols/http/v2/client.rs#L519-L572
[pg-h2inuse]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/http/v2.rs#L402-L426
[pg-h2spawn]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/http/v2.rs#L167-L206
[pg-h2win]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/http/v2.rs#L541-L547
[pg-prefver]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/mod.rs#L779-L785
[pg-testreuse]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/mod.rs#L813-L835
[pg-keepalive]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/mod.rs#L105-L110
[pg-offload]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/mod.rs#L117-L125
[pg-admission]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/connectors/admission.rs#L15-L131
[pg-peerhash]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/upstreams/peer.rs#L876-L912
[pg-peer-defaults]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/upstreams/peer.rs#L645-L693
[pg-policy]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/upstreams/peer.rs#L418-L485
[pg-resolve]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/upstreams/peer.rs#L809
[pg-node]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-pool/src/connection.rs#L97-L148
[pg-emptynode]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-pool/src/connection.rs#L240-L266
[pg-idlepoll]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-pool/src/connection.rs#L349-L446
[pg-lru]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-pool/src/lru.rs#L43-L135
[pg-retrytype]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-error/src/lib.rs#L61-L81
[pg-errwhile]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-proxy/src/proxy_trait.rs#L858-L884
[pg-failconnect]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-proxy/src/proxy_trait.rs#L886-L902
[pg-maxretries]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/server/configuration/mod.rs#L132-L136
[pg-conf-default]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/server/configuration/mod.rs#L222-L265
[pg-close-timeout]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/server/mod.rs#L67-L72
[pg-grace]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/server/mod.rs#L889-L913
[pg-sendfds]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/server/mod.rs#L285-L334
[pg-fdretry]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-core/src/server/transfer_fd/mod.rs#L269-L271
[pg-rt]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-runtime/src/lib.rs#L295-L307
[pg-rt-doc]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-runtime/src/lib.rs#L15-L24
[pg-rt-random]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-runtime/src/lib.rs#L733-L739
[pg-timeout]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/lib.rs#L17-L33
[pg-timeout-poll]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/lib.rs#L124-L147
[pg-fast-threshold]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/fast_timeout.rs#L39-L68
[pg-timer-bench]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/timer.rs#L23-L29
[pg-timer-clock]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/timer.rs#L144-L179
[pg-timer-reg]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/timer.rs#L206-L237
[pg-timer-fork]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-timeout/src/timer.rs#L243-L253
[pg-case]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/pingora-http/src/lib.rs#L15-L20
[pg-tinyufo]: https://github.com/cloudflare/pingora/blob/cdf55a0f6e9daa73f4814e11e0ca88ea8069b77d/tinyufo/README.md
[rs-root]: https://github.com/rustsec/advisory-db
[rs-25-0037]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2025-0037.md
[rs-25-0070]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2025-0070.md
[rs-26-0033]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2026-0033.md
[rs-26-0034]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2026-0034.md
[rs-26-0035]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-cache/RUSTSEC-2026-0035.md
[rs-26-0388]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2026-0388.md
[rs-26-0389]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2026-0389.md
[rs-26-0390]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-proxy/RUSTSEC-2026-0390.md
[blog-build]: https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/
[blog-smug]: https://blog.cloudflare.com/resolving-a-request-smuggling-vulnerability-in-pingora/
[blog-oss]: https://blog.cloudflare.com/pingora-oss-smuggling-vulnerabilities/
[rfc-96]: https://www.rfc-editor.org/rfc/rfc9112#section-9.6
[rfc-922]: https://www.rfc-editor.org/rfc/rfc9110#section-9.2.2
