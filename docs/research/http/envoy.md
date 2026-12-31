# Envoy (C++)

An L7 proxy whose HTTP codecs, buffers and limits were built to face untrusted peers on both sides, and whose changelog records, one CVE at a time, which limits were missing.

| Field                | Value                                                                                                              |
| -------------------- | ------------------------------------------------------------------------------------------------------------------ |
| Language             | C++                                                                                                                |
| License              | Apache-2.0                                                                                                         |
| Repository           | [envoyproxy/envoy]                                                                                                 |
| Reviewed revision    | `5c9134cb42dcf8296e4bfa0d37911f32ab12df74` (`1.41.0-dev`, December 30, 2026)                                       |
| Category             | Proxy: server and client codecs, pooling, policy                                                                   |
| HTTP/1.1 parser      | QUICHE `BalsaFrame` behind `BalsaParser`; `http-parser` retired                                                    |
| HTTP/2 framer        | `nghttp2` by default; QUICHE `oghttp2` behind a flag that has been turned on three times and off again three times |
| TLS                  | BoringSSL behind a transport-socket interface                                                                      |
| I/O model            | libevent readiness loop, one per worker thread; callbacks                                                          |
| Related in this tree | [nghttp2](./nghttp2.md), [security](./security.md), [client policy](./client-policy.md), [concepts](./concepts.md) |

---

## Overview

### What it solves

Envoy terminates HTTP on one side and originates it on the other. It therefore runs a server and a client codec for each protocol version, translates between versions, and holds data in between whenever the two peers disagree about speed. Three parts of it are worth studying for `sparkles:http`:

- a [backpressure](./concepts.md#backpressure) chain that runs from a socket write buffer through every layer back to the other socket;
- a taxonomy of timeouts in which each one answers a different attack or failure;
- hardening counters for HTTP/2 that are independent of the framing library underneath.

### Design philosophy

Limits are soft and are expressed as watermarks. The flow-control document states the rule every layer follows:

> When a buffer contains more data than the configured limit, the high watermark callback will fire, kicking off a chain of events which eventually informs the data source to stop sending data. This back-off may be immediate (stop reading from a socket) or gradual (stop HTTP/2 window updates) so all buffer limits in Envoy are considered soft limits. — [`source/docs/flow_control.md`][fc-overview]

Defaults favour a trusted service mesh. The edge guide says so directly: "the default settings are tailored for the service mesh use case, and some values need to be adjusted when using Envoy as an edge proxy" ([`edge.rst`][edge]). Many numbers in the [limits table](#limits-hardening) below are therefore the wrong ones to copy.

---

## How it works

A downstream byte takes this path:

```text
socket ─▶ Network::ConnectionImpl (read buffer, transport socket = TLS)
       ─▶ codec dispatch()                  Http1::ConnectionImpl / Http2::ConnectionImpl
       ─▶ RequestDecoder callbacks          ConnectionManagerImpl::ActiveStream
       ─▶ filter chain                      decodeHeaders / decodeData / decodeTrailers
       ─▶ router filter ─▶ connection pool ─▶ upstream codec ─▶ upstream socket
```

The codec receives a mutable buffer in `dispatch(Buffer::Instance&)`, drains what it consumed and leaves the rest. It pushes events into a decoder interface. The HTTP/1 loop hands the parser one buffer slice at a time and stops early if the parser was paused ([`ConnectionImpl::dispatch`][h1-dispatch]).

A stream is the unit of everything above the codec. The documentation notes that "Envoy handles each HTTP/1 request as a stream, so they apply to HTTP/1 requests too" ([`timeouts.rst`][to-streams]); timeouts, resets and accounting have one implementation for both versions.

---

## Architecture & I/O boundary

- **The codec is nearly sans-I/O, but not quite.** `dispatch` consumes a buffer and never reads a socket. Output, however, goes straight to `connection().write(*output_buffer_, false)` ([`flushOutput`][h1-flush]), and codecs create timers on the connection's dispatcher. Tests run codecs over a mocked `Network::Connection`. Compare [sans-I/O](./concepts.md#sans-io) libraries, which return the bytes.
- **Callbacks re-enter.** A decoder callback can reset the stream, close the connection or write a response while the parser is still on the stack. Envoy pays for this with deferred deletion, `dispatching_` assertions and a flag that exists only to break a recursion: `maybeDrainDueToPrematureResets` closes the connection, which resets all streams, which calls `maybeDrainDueToPrematureResets` ([comment][premature]). Several advisories are the same shape, for example filters running on a stream that was already reset ([CVE-2026-26311][cve-26311]).
- **Threads share nothing on the data path.** Each worker has its own loop, connections and connection pools ([pool count][pool-count]). Circuit-breaker counters are the exception: they are atomics shared by all workers, and "races between threads may allow limits to be potentially exceeded" ([`circuit_breaking.rst`][cb-race]).
- **Work per wakeup is bounded, but not by default.** `http.max_requests_per_io_cycle` defers requests decoded beyond a limit to the next loop iteration; the default is `UINT32_MAX` ([setting][max-per-io]).

---

## HTTP/1.1 parsing & framing

**Parser.** `BalsaParser` adapts QUICHE's `BalsaFrame`. The old Node.js `http_parser` wrapper is still in the tree, but `ConnectionImpl` constructs `BalsaParser` unconditionally ([constructor][h1-ctor]). Switching parsers meant reproducing the old one's accidents: `isUrlValid` is "crafted to match the URL validation behavior of the http-parser library", including its "quirk of allowing any number of '@' characters in host as long as they are not consecutive" ([source][balsa-url]). A lenient grammar, once shipped, becomes a compatibility contract.

**Token validation** is a 256-bit mask in four `uint64_t` words, built by `consteval`, tested with one shift and one AND per byte ([mask][balsa-mask]). Methods are matched against a sorted list by binary search unless custom methods are allowed.

**Framing decisions.** The checks sit in the codec and are few and strict ([`onHeadersCompleteImpl`][h1-framing]):

| Input                                                  | Result                                                                                            |
| ------------------------------------------------------ | ------------------------------------------------------------------------------------------------- |
| `Transfer-Encoding` and `Content-Length` together      | `400`, unless `allow_chunked_length` is set, in which case `Content-Length` is dropped            |
| `Transfer-Encoding` other than exactly `chunked`       | `501`                                                                                             |
| `Transfer-Encoding` on `CONNECT`                       | `501`                                                                                             |
| Non-zero `Content-Length` on `CONNECT`                 | `400`                                                                                             |
| Several `Content-Length` lines                         | parse error (`disallow_multiple_content_length`)                                                  |
| Lone `CR` in a chunk extension                         | parse error (`disallow_lone_cr_in_chunk_extension`)                                               |
| Obsolete line folding                                  | joined into one value by default; rejected with `reject_obsolete_line_folding` ([entry][cl-fold]) |
| Bytes after a complete response on a client connection | connection error                                                                                  |

`Transfer-Encoding` is stored as a combined value, so a repeated line becomes `chunked,chunked` and fails the equality test. This is the simplest form of the rule in [request smuggling](./concepts.md#request-smuggling): recognise one spelling and reject the rest.

**Strictness is configured per check**, in the validation policy passed to the parser ([policy][balsa-policy]). One of them, `disallow_stray_data_after_chunk`, is still off: `strict_chunk_parsing` is a false-by-default runtime guard with the note "Flip to true after prod testing" ([guard][strict-chunk]).

**Extraneous response data.** The client codec pauses after one response and treats remaining bytes as an error: "Extraneous data after a response is complete indicates an error" ([source][h1-extra]). The upstream pool never pipelines, "so that only a single downstream request must be reset if the upstream connection is severed" ([`connection_pooling.rst`][pool-h1]). Together the two rules remove response-queue poisoning within one dispatch.

**Upgrades** need more than framing. A generic `Upgrade` whose tunnel data was written before the upstream answered `101` let an attacker's payload be read as a pipelined request by an ordinary keep-alive backend, and the dirty connection returned to the shared pool ([CVE-2026-73548][cve-73548]). The fix pauses the tunnel body until the upgrade is accepted. A related advisory covered accepting `200` as a successful upgrade ([CVE-2024-23326][cve-23326]). `h2c` upgrades are never honoured: the headers are stripped ([source][h1-h2c]).

**Header map.** [`HeaderMapImpl`][hmap-doc] combines three structures:

1. a doubly linked list in arrival order, pseudo-headers first;
2. a table of raw pointers for the well-known fields (about fifty for a request), reached by accessor (`headers.Path()`) or, when decoding by name, through a compiled string map;
3. a hash map built lazily on the first lookup by name once the map has at least three entries; the constant is described as the "optimal hard-coded value based on benchmarks" ([source][hmap-lazy]).

Repeated values of a well-known field are joined with commas; other repeated fields stay as separate entries ([interface][hmap-add]). Two consequences were security bugs. RBAC matched `internal: true` sent twice against the joined string `true,true`, so a deny rule did not fire ([CVE-2026-26308][cve-26308]); the older [CVE-2020-25017][cve-25017] was the opposite error, in which only the first of several values was seen. An API that returns one value for a field that can repeat is a trap in either form.

---

## HTTP/2

**Framer.** Envoy delegates framing and HPACK to a library and keeps policy outside it. The planned move from `nghttp2` to Google's `oghttp2` shows what a framer replacement costs: the default changed to `oghttp2` in 1.29.0, back in 1.29.2 and 1.30.0, to `oghttp2` in 1.31.0, back in 1.31.2 and 1.32.0, to `oghttp2` in 1.34.0 ([1.29.0][cl-129], [1.29.2][cl-1292], [1.31.0][cl-131], [1.31.2][cl-1312], [1.34.0][cl-134]), and is off again at the reviewed revision, to return "once performance aligns with nghttp2" and an open issue is resolved ([guard][og-guard]). The pending bug fixes list behaviours that no conformance suite had caught:

- `DATA` frames as large as the peer's `SETTINGS_MAX_FRAME_SIZE` changed the ratio of `WINDOW_UPDATE` to `DATA` frames, so honest clients tripped the flood counter; output is now capped at 16 KiB frames ([entry][cl-cap]);
- trailers were dropped when the body exactly exhausted the peer's window, "for example a 65535-byte gRPC response to a client using the default initial window" ([entry][cl-trailers]).

**[Flow control](./concepts.md#flow-control)** is manual. Automatic window updates are turned off in the library ([option][h2-opts]), and a stream's bytes are marked consumed only while its `readDisable` count is zero ([`readDisable`][h2-readdisable]). Two details matter:

- When a stream is destroyed, its unconsumed bytes are returned to the connection window. The comment explains that otherwise "any stream deleted with outstanding window will contribute to a slow connection-window leak" ([source][h2-recoup]).
- Reads resume on a later loop callback rather than inside `readDisable(false)`, "to avoid reentrant and deep call stacks" ([source][h2-readdisable]).

**[Priority](./concepts.md#stream-priority)** is not implemented. Closed streams are not retained for the RFC 7540 dependency tree, which "saves a tremendous amount of memory in cases where there are a large number of kept alive HTTP/2 connections" ([option][h2-opts]).

**[HPACK](./concepts.md#hpack).** Both directions default to a 4096-byte dynamic table ([limits][h2-limits]). Decoded headers arrive one field at a time, and the running total is checked after each. What the total includes has been fixed twice in 2026, see [below](#limits-hardening).

**Client side.** The number of streams the peer allows is treated as unlimited until its `SETTINGS` arrive, because Envoy "might want to create more than 100 streams before receiving the HTTP/2 SETTINGS frame from the server" ([option][h2-client-opts]).

---

## TLS & ALPN

TLS is a transport socket underneath the codec, implemented on BoringSSL, and invisible to it. Writes are cut into 16384-byte pieces, one TLS record each ([`ssl_socket.cc`][tls-write]). For upstreams with automatic protocol selection, [ALPN](./concepts.md#alpn) picks HTTP/2 or HTTP/1.1 after the handshake, so the codec is created on a connection that is already open. `CodecClient::connect` handles both cases ([source][codec-client]).

The TLS inspector peeks at the ClientHello before choosing a filter chain. That, and session resumption across policy changes, are proxy concerns not repeated here; see [TLS](./tls.md).

---

## Connection lifecycle

### Timeouts

The timeout list is the most reusable part of Envoy's design, since each entry covers a gap left by the others ([`timeouts.rst`][to-table]):

| Timeout                            | Runs from … until                                            | Default         | What only it catches                                          |
| ---------------------------------- | ------------------------------------------------------------ | --------------- | ------------------------------------------------------------- |
| `connect_timeout` (upstream)       | connect start until the TLS handshake completes              | 5 s             | black-holed or slow-to-accept origins                         |
| `transport_socket_connect_timeout` | accept until the TLS handshake completes                     | none            | clients that connect and never finish TLS                     |
| `request_headers_timeout`          | stream start until all request headers arrive                | none            | slow headers                                                  |
| `request_timeout`                  | stream start until the whole request is received and decoded | none            | slow bodies; stops when the response starts                   |
| `stream_idle_timeout`              | last activity on the stream                                  | 5 min           | stalled streams, including a peer that never opens its window |
| `max_stream_duration`              | stream start, regardless of activity                         | none            | trickles: activity that keeps an idle timer alive             |
| route `timeout`                    | end of request until the response is complete                | 15 s            | slow origins; must be `0` for streaming responses             |
| `per_try_timeout`                  | attempt start until response headers                         | route `timeout` | one slow attempt using up the whole budget                    |
| `per_try_idle_timeout`             | last activity on the attempt                                 | none            | an attempt that starts and then stalls                        |
| `pending_rq_timeout`               | enqueue until a pooled connection is available               | none            | pool exhaustion                                               |
| `idle_timeout` (connection)        | the last stream ends                                         | 1 h             | leaked keep-alive connections; pings do not count as activity |
| `max_connection_duration`          | connection open                                              | none            | connections pinned to old addresses                           |
| `drain_timeout`                    | graceful `GOAWAY` until the final `GOAWAY`                   | 5 s             | requests already in flight when shutdown starts               |

`stream_idle_timeout` acquired its window-stall role from [CVE-2020-12604][cve-12604]: once the upstream had finished, a response buffered behind a closed client window was held by no timer at all. An idle timer is not sufficient by itself, however. Any progress resets it, and `max_stream_duration` is off by default. Bandit received an advisory in 2026 for exactly that trickle ([see the comparison](./sans-io.md#what-the-2026-advisories-teach)).

### Pooling, retries and circuit breakers

- **[Pool](./concepts.md#connection-pool).** One pool per worker, host, protocol, priority and transport-socket options. HTTP/2 uses a single connection until a stream or request limit is hit. A connection that receives `GOAWAY` is drained, not closed.
- **[Happy Eyeballs](./concepts.md#happy-eyeballs).** Addresses are interleaved by family, and the next attempt starts after 300 ms ([doc][pool-he]).
- **Circuit breakers** are per cluster and priority: 1024 connections, 1024 pending requests, 1024 active requests, 3 concurrent retries ([defaults][cb-defaults]). They count concurrency, not error rate.
- **Retry budget.** Optional: retries may be at most 20 % of active and pending requests, with a floor of 3 concurrent ([implementation][retry-budget]). The documentation recommends it over the fixed limit; either way the point is that "the overall retry volume cannot explode and cause large scale cascading failure" ([`circuit_breaking.rst`][cb-retries]).
- **[Retry](./concepts.md#replay-and-retry) conditions** are a bit set, off unless configured. Overflow and `RST_STREAM(NO_ERROR)` are never retried. `reset-before-request` allows a retry only if "we haven't sent any bytes upstream", and `refused-stream` only for `REFUSED_STREAM`; the wider `reset` and `5xx` conditions retry whatever the method ([`wouldRetryFromReset`][retry-reset]). Backoff is fully jittered and exponential from a 25 ms base ([base][retry-base]). A retry takes a slot from the budget before the timer starts, so sleeping retries count.

### Graceful shutdown

Envoy sends `GOAWAY` with the maximum stream ID, accepts streams for `drain_timeout`, then sends a final `GOAWAY` with the real last ID ([drain][to-drain]). HTTP/1 has no equivalent, so the connection closes once idle. A 2026 change stopped waiting out the _delayed close_ on a connection that carried no request during the drain: while it waited, "Envoy ignored any request a pooling client sent on it, so that request was never answered" ([entry][cl-delayed]). See [graceful shutdown](./concepts.md#graceful-shutdown).

---

## Memory, buffers & backpressure

**Buffer.** `OwnedImpl` is a queue of 16 KiB slices ([size][buf-slice]). A read reserves up to eight at once, 128 KiB, handed to one `readv` ([reservation][buf-reserve]), and unused slices return to a thread-local free list. Moving a buffer moves slices, except that fragments below 512 bytes are copied into the tail slice when they fit ([threshold][buf-copy], [`coalesceOrAddSlice`][buf-coalesce]). The copy is a security measure: before it, one-byte HTTP/2 frames each kept their own allocation rounded to 4 KiB, for "one to two orders of magnitude more than configured buffer limits" ([CVE-2020-12603][cve-12603]; the HTTP/1 chunk version is [CVE-2020-8659][cve-8659]).

**Watermarks.** `WatermarkBuffer` fires `above_high_watermark` when its length exceeds the limit and `below_low_watermark` when it drains to half, and records which side it is on so each fires once ([implementation][wm-check]). Read reservations shrink as the buffer approaches the limit, so one read cannot overshoot far ([`reserveForRead`][wm-reserve]).

**Propagation.** Each blocked consumer calls `readDisable(true)` on its producer:

```text
downstream socket write buffer full
  └▶ every stream on that connection: runHighWatermarkCallbacks()
       └▶ router filter: upstream stream.readDisable(true)
            ├▶ HTTP/1 upstream: stop reading the socket
            └▶ HTTP/2 upstream: stop granting WINDOW_UPDATE for that stream
```

Three rules make this work, and each one is a place to go wrong:

1. **`readDisable` counts.** A stream can be blocked by the socket and by its HTTP/2 window at once, and must resume only when both clear ([doc][fc-count]).
2. **New streams inherit the state.** A stream created on a connection already above its watermark gets the high callback immediately ([doc][fc-inherit]).
3. **Stopping reads must not hide a close.** Upstream connections disable early close detection while reads are off, so that data is processed before the FIN ([source][codec-early]).

**Accounting under pressure.** Each stream can own a memory account. Accounts are kept in eight power-of-two size classes, and on overload the largest classes are reset first, at most 50 streams per pass so that the watchdog does not fire ([`resetAccountsGivenPressure`][wm-accounts]).

---

## Limits & hardening

### Defaults

| Limit                                                  | Default                                            | Source                   |
| ------------------------------------------------------ | -------------------------------------------------- | ------------------------ |
| Request header block                                   | 60 KiB                                             | [constants][lim-hdr]     |
| Response header block                                  | 80 KiB (HTTP/1), 60 KiB (HTTP/2)                   | [constant][lim-resp]     |
| Header fields per message                              | 100                                                | [constants][lim-hdr]     |
| Per-connection buffer                                  | 1 MiB (edge guide: 32 KiB)                         | [listener][lim-buf]      |
| Queued HTTP/1 responses before another request is read | 2                                                  | [constant][lim-h1resp]   |
| `SETTINGS_MAX_CONCURRENT_STREAMS`                      | 1024 (edge guide: 100)                             | [limits][h2-limits]      |
| Initial stream window                                  | 16 MiB (edge guide: 64 KiB)                        | [limits][h2-limits]      |
| Initial connection window                              | 24 MiB (edge guide: 1 MiB)                         | [limits][h2-limits]      |
| HPACK dynamic table                                    | 4096 bytes                                         | [limits][h2-limits]      |
| `CONTINUATION` frames per header block                 | 512 (server), 1024 (client)                        | [options][h2-cont]       |
| Outbound frames queued, all types                      | 10000                                              | [limits][h2-limits]      |
| Outbound `PING`, `SETTINGS`, `RST_STREAM` queued       | 1000                                               | [limits][h2-limits]      |
| Consecutive empty `HEADERS`/`CONTINUATION`/`DATA`      | 1                                                  | [limits][h2-limits]      |
| Inbound `PRIORITY` frames                              | 100 × (1 + active streams)                         | [check][pc-inbound]      |
| Inbound `WINDOW_UPDATE` frames                         | 5 + 2 × (active streams + 10 × `DATA` frames sent) | [check][pc-inbound]      |
| Premature resets                                       | half of 500 streams that live at most 1 s          | [check][premature-check] |

### The HTTP/2 flood family

Envoy 1.11.1 (August 13, 2019) added all five frame counters at once ([changelog][cl-1111]) in answer to the coordinated 2019 disclosure. `ProtocolConstraints` still holds them in about 140 lines, separate from the framer ([source][pc-all]):

| Attack                                                                                 | Mechanism                                                           | Counter                                              |
| -------------------------------------------------------------------------------------- | ------------------------------------------------------------------- | ---------------------------------------------------- |
| Ping, reset and settings floods ([9512][cve-9512], [9514][cve-9514], [9515][cve-9515]) | each inbound frame provokes an outbound one; the peer does not read | outbound control frames in the queue                 |
| Priority "resource loop" ([9513][cve-9513])                                            | churn in the dependency tree                                        | `PRIORITY` frames per stream                         |
| Empty frames ([9518][cve-9518])                                                        | CPU per frame without progress                                      | consecutive empty frames without `END_STREAM`        |
| Rapid reset ([CVE-2023-44487][cve-44487])                                              | open and reset; `MAX_CONCURRENT_STREAMS` never reached              | premature resets as a share of all streams           |
| `CONTINUATION` flood ([memory][cve-27919], [CPU][cve-30255])                           | a header block that never ends                                      | frame count and decoded size, checked while decoding |

Three design points:

- **Outbound frames are counted until the socket has taken them.** The counter is decremented by a releasor attached to the buffer fragment, not when the frame is encoded ([`incrementOutboundFrameCount`][pc-out]). Counting encoded frames would miss the case in which the peer stops reading.
- **Allowances scale with useful work.** `WINDOW_UPDATE` frames are allowed in proportion to `DATA` frames sent, so a long honest connection is not killed. The allowance originally grew with every stream ever _opened_. It now uses _active_ streams, and closing a stream removes its allowance ([source][pc-active]).
- **Rapid reset is judged as a ratio.** After 500 streams, the connection is closed if half of them were reset within a second and never answered. The early exit fires as soon as that outcome is certain ([source][premature-check]). The `nghttp2` limiter adds a token bucket with a burst of 1000 and 33 per second ([option][h2-reset]).

### Accounting gaps, 2019 to 2026

Limits existed in each of the following cases. The bug was in what they counted:

| Advisory                                         | The limit that existed                    | What escaped it                                                                                                                                                  |
| ------------------------------------------------ | ----------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [CVE-2019-15226][cve-15226] (2019)               | total header bytes                        | the check itself re-summed all headers after each one: O(n²)                                                                                                     |
| [CVE-2020-12605][cve-12605] (2020)               | header bytes, HTTP/1                      | the request URL and incomplete header lines                                                                                                                      |
| [CVE-2020-8661][cve-8661] (2020)                 | request limits                            | responses to pipelined requests, including locally generated `400`s                                                                                              |
| [CVE-2024-27919][cve-27919] (2024)               | header map limits                         | regression in 1.29.0: the limit was detected but the stream was not reset                                                                                        |
| [CVE-2026-47774][cve-47774] (June 2026)          | encoded HPACK bytes; decoded header bytes | `cookie` crumbs, which are collected in a side buffer to be joined later                                                                                         |
| [CVE-2026-73550][cve-73550] (August 2026)        | decoded header bytes                      | a `host` field that is discarded when `:authority` exists: copied first, dropped before being charged. 50 connections and 50 streams made about 200 GB of copies |
| [GHSA-52cx-m73j-92f5][ghsa-52cx] (December 2026) | varint overflow check at 64 bits          | an HPACK index truncated to 32 bits afterwards, so `2^32 + 1` meant 1                                                                                            |

The 2026 cases share one cause. An HPACK indexed field costs one byte on the wire and expands to a table entry, so any code path that copies a decoded field before charging it is an amplifier. The present code charges cookies and discarded hosts in one function, [`checkHeaderLimits`][h2-checklimits].

### Header validation as a layer

The Universal Header Validator (UHV) moves semantic validation out of the codecs into one extension with per-version subclasses ([interface][uhv]). It covers methods, `:path` character sets, host and authority syntax, the `Transfer-Encoding`/`Content-Length` conflict and path normalisation. The benefit, in our reading, is a single accepted language: `http_parser`, `nghttp2` and QUICHE each had their own, and the union reached the router. The HTTP/1 validator works through the RFC sections in order with the clauses quoted above each check ([source][uhv-h1]).

It remains off after years: its runtime guard waits for the day "when UHV is sufficiently tested" ([guard][uhv-guard]) and the code sits behind `#ifndef ENVOY_ENABLE_UHV`. Validation that is retrofitted must be bug-compatible with everything already deployed.

Neighbouring advisories define the scope such a layer needs:

- encoded slashes ([CVE-2021-29492][cve-29492]) and dot segments with parameters, `/..;` ([CVE-2026-73551][cve-73551]);
- `#fragment` treated as part of the path ([CVE-2021-32779][cve-32779]);
- mixed-case schemes ([CVE-2023-35944][cve-35944]);
- HTTP/3 to HTTP/1 smuggling through a headers-only request with non-zero `Content-Length` ([CVE-2026-48743][cve-48743]).

### Overload manager

Resource monitors (heap, cgroup memory, CPU, connections) publish a pressure from 0 to 1, by default every second ([interval][overload-int]). Triggers map a pressure to an action, either as a threshold or as a linear ramp ([doc][overload]). In rough order of severity: shorten timeouts, disable keep-alive, reset the streams holding most memory, answer `503`, reject connections, stop accepting. The ramped idle timeout is the notable one, since it reclaims memory without failing any request. The newest shed point refuses an HTTP/2 stream with `REFUSED_STREAM` "before allocating stream or header objects" ([entry][cl-shed]).

---

## Performance techniques

- Slice moves instead of copies across the proxy path; copying only below 512 bytes ([buffers](#memory-buffers-backpressure)).
- Pointer slots for common headers, so routing does not hash.
- Runtime guards latched at connection construction. Looking a flag up per header had become measurable ([entry][cl-latch]).
- Response coalescing: HTTP/1 output is built in one buffer and written once per flush, with an empty tracking fragment appended rather than a tagged write ([source][h1-sentinel]).
- `TCP_NODELAY` on every upstream connection ([source][codec-early]).

Envoy publishes no figures in the reviewed files that can be compared with other subjects here. See [benchmarks](./benchmarks.md).

---

## Lessons for `sparkles:http`

1. **Charge before copying.** Give the decoder a single `account(name.length + value.length + 32)` call that runs for every decoded field, including ones that will be joined, dropped or rejected. A test should replay one large indexed field through every special case: `cookie`, `host`, `te`, unknown pseudo-headers.
2. **Count queued frames until the completion arrives.** With owned buffers the moment is explicit: decrement when the `send` completion returns the buffer. This is simpler than Envoy's releasor fragments and equally exact.
3. **Keep flood counters in a separate struct.** The struct needs frame type, flags, length and the number of active streams. It holds no I/O, so it can be tested with a table of frame sequences.
4. **Make backpressure a set of reasons, not a flag.** Envoy uses a count. A small bit set (`socketFull`, `windowClosed`, `consumerSlow`) gives the same resumption rule and shows in a debugger who is holding the stream. A pull-based fiber consumer removes most of the callback machinery: not calling `recv` is `readDisable(true)`.
5. **Return the window when a stream dies.** Cancellation is routine under structured concurrency, so every cancelled stream must credit its unread bytes to the connection window.
6. **Use the timeout table as a checklist.** For the client: connect including TLS, pool wait, response headers, body idle, and total. A total deadline is the only protection against trickles and should have a default.
7. **Do not copy the mesh defaults.** 16 MiB and 24 MiB windows with 1024 streams allow a peer to park gigabytes. The edge guide's 64 KiB and 1 MiB are nearer to what an allocation-bounded server can promise.
8. **Ship strict.** `reject_obsolete_line_folding`, `strict_chunk_parsing` and UHV are all opt-in years later, because the lenient behaviour shipped first.
9. **Refuse early.** `REFUSED_STREAM` before any allocation is the cheapest correct answer, and it tells the client that a [retry is safe](./concepts.md#replay-and-retry).

---

## Strengths

- Backpressure is complete: no path between the two sockets buffers without a watermark.
- Hardening is layered above the framing library, so it survived three framer switches.
- Changelogs and advisories describe root causes precisely.
- Nearly every behaviour change has a guard that restores the old behaviour.

## Weaknesses

- Callback re-entrancy is a permanent source of use-after-free bugs.
- Per-request heap work: list nodes, shared pointers, virtual calls and type-erased callbacks.
- Unsafe edge defaults are documented rather than changed.
- Two HTTP/2 framers and conditional UHV multiply the number of configurations to test.

---

## Key design decisions and trade-offs

| Decision                                       | Rationale                                                   | Trade-off                                                                    |
| ---------------------------------------------- | ----------------------------------------------------------- | ---------------------------------------------------------------------------- |
| Soft watermarks instead of hard limits         | Producers need time to stop; HTTP/2 can only stop gradually | Peak memory exceeds the configured figure by up to one read or window        |
| One `stream` abstraction for HTTP/1 and HTTP/2 | One set of timeouts, resets and filters                     | HTTP/1 resets become connection closes                                       |
| Third-party framer, own policy layer           | Mature HPACK and framing; policy can evolve                 | Copies at the boundary; the framer's frame-size choice broke a flood counter |
| No HTTP/1 pipelining upstream                  | One failure affects one request; no response mix-ups        | One connection per concurrent request                                        |
| Shared atomic circuit breakers across workers  | One limit per cluster is what operators expect              | Eventually consistent; may overshoot                                         |
| Runtime guard per behaviour change             | Operators can roll back without a rebuild                   | Hundreds of flags; strict modes stay off                                     |
| Linked-list header map with pointer slots      | Stable addresses, order preserved, O(1) for hot fields      | Allocation per field, poor locality                                          |

---

## Sources

- Source tree at `5c9134cb42dcf8296e4bfa0d37911f32ab12df74`: `source/common/http/{http1,http2}`, `source/common/buffer`, `source/common/router`, `source/docs`.
- Operator documentation in `docs/root`: timeouts, edge practice, circuit breaking, connection pooling, overload manager.
- Changelogs from 1.11.1 to `current`.
- [Published security advisories][advisories], read December 30, 2026.
- For the framer itself see [nghttp2](./nghttp2.md). Proxygen, Meta's comparable C++ stack, is not analysed here.

<!-- References -->

[envoyproxy/envoy]: https://github.com/envoyproxy/envoy
[advisories]: https://github.com/envoyproxy/envoy/security/advisories
[fc-overview]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/docs/flow_control.md#L3-L9
[fc-count]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/docs/flow_control.md#L64-L79
[fc-inherit]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/docs/flow_control.md#L311-L317
[edge]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/configuration/best_practices/edge.rst#L6-L28
[h1-dispatch]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L655-L714
[h1-extra]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L645-L653
[h1-flush]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L363-L373
[h1-sentinel]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L337-L348
[h1-ctor]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L543-L552
[h1-framing]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L898-L954
[h1-h2c]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L870-L879
[lim-h1resp]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.cc#L66
[lim-resp]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/codec_impl.h#L32
[lim-hdr]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/envoy/http/codec_runtime_overrides.h#L11-L13
[lim-buf]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/listener_manager/listener_impl.cc#L442
[to-streams]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/faq/configuration/timeouts.rst#L201-L222
[to-table]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/faq/configuration/timeouts.rst#L50-L120
[to-drain]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/faq/configuration/timeouts.rst#L174-L196
[premature]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/conn_manager_impl.cc#L890-L908
[premature-check]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/conn_manager_impl.cc#L866-L939
[max-per-io]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/conn_manager_impl.cc#L68-L71
[cb-race]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/intro/arch_overview/upstream/circuit_breaking.rst#L71-L78
[cb-retries]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/intro/arch_overview/upstream/circuit_breaking.rst#L40-L45
[cb-defaults]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/upstream/upstream_impl.cc#L2508-L2511
[retry-budget]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/upstream/resource_manager_impl.h#L183-L200
[retry-reset]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/router/retry_state_impl.cc#L445-L504
[retry-base]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/router/retry_state_impl.cc#L91
[pool-count]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/intro/arch_overview/upstream/connection_pooling.rst#L128-L143
[pool-h1]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/intro/arch_overview/upstream/connection_pooling.rst#L11-L18
[pool-he]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/intro/arch_overview/upstream/connection_pooling.rst#L102-L115
[balsa-url]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/balsa_parser.cc#L90-L146
[balsa-mask]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/balsa_parser.cc#L31-L52
[balsa-policy]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http1/balsa_parser.cc#L182-L204
[strict-chunk]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/runtime/runtime_features.cc#L509-L510
[og-guard]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/runtime/runtime_features.cc#L490-L492
[uhv-guard]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/runtime/runtime_features.cc#L415-L418
[uhv]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/extensions/http/header_validators/envoy_default/header_validator.h#L21-L84
[uhv-h1]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/extensions/http/header_validators/envoy_default/http1_header_validator.cc#L150-L311
[hmap-doc]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/docs/header_map.md#L3-L15
[hmap-lazy]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/header_map_impl.cc#L26
[hmap-add]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/envoy/http/header_map.h#L268-L281
[h2-limits]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http_option_limits.h
[h2-readdisable]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L525-L558
[h2-recoup]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L1662-L1668
[h2-checklimits]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L1776-L1798
[h2-opts]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L2273-L2283
[h2-cont]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L2318-L2359
[h2-reset]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L2323-L2331
[h2-client-opts]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L2349-L2354
[pc-all]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/protocol_constraints.cc
[pc-out]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/protocol_constraints.cc#L25-L48
[pc-inbound]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/protocol_constraints.cc#L93-L120
[pc-active]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/protocol_constraints.h#L72-L93
[tls-write]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/tls/ssl_socket.cc#L349
[codec-client]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/codec_client.cc#L47-L61
[codec-early]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/codec_client.cc#L29-L44
[buf-slice]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/buffer_impl.h#L345
[buf-reserve]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/buffer_impl.h#L728-L729
[buf-copy]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/buffer_impl.cc#L19
[buf-coalesce]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/buffer_impl.cc#L323-L343
[wm-check]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/watermark_buffer.cc#L125-L167
[wm-reserve]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/watermark_buffer.cc#L87-L108
[wm-accounts]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/buffer/watermark_buffer.cc#L209-L245
[overload-int]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/configuration/operations/overload_manager/overload_manager.rst#L21-L22
[overload]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/docs/root/configuration/operations/overload_manager/overload_manager.rst#L195-L250
[cl-1111]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.11.1.yaml#L4-L57
[cl-129]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.29.0.yaml#L36-L37
[cl-1292]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.29.2.yaml#L6-L8
[cl-131]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.31.0.yaml#L16-L17
[cl-1312]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.31.2.yaml#L14-L15
[cl-134]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.34.0.yaml#L11
[cl-latch]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/1.40.0.yaml#L1397-L1405
[cl-cap]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/current/bug_fixes/http2__oghttp2-cap-data-frame-payload.rst
[cl-trailers]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/current/bug_fixes/http2__oghttp2-trailers-after-exhausted-window.rst
[cl-delayed]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/current/minor_behavior_changes/http__http1-skip-delayed-close-on-idle-drain.rst
[cl-fold]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/current/new_features/http__http1-reject-obsolete-line-folding.rst
[cl-shed]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/changelogs/current/new_features/overload_manager__http2-server-reset-stream-on-begin-headers.rst
[cve-9512]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-hm8q-x6qm-xxvw
[cve-9513]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-x9p2-x3fp-7v9x
[cve-9514]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-q24r-4w7h-qv3p
[cve-9515]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-5m79-fj88-wc5m
[cve-9518]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-rj7v-w93w-4cw8
[cve-15226]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-mxrr-6x92-4x7v
[cve-8659]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-jwcm-4pwp-c2qv
[cve-8661]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-36cq-ww7h-p4j7
[cve-12603]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-pc38-4q6c-85p6
[cve-12604]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-8hf8-8gvw-ggvx
[cve-12605]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-fjxc-jj43-f777
[cve-25017]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-2v25-cjjq-5f4w
[cve-29492]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-4987-27fx-x6cf
[cve-32779]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-r222-74fw-jqr9
[cve-35944]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-pvgm-7jpg-pw5g
[cve-44487]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-jhv4-f7mr-xx76
[cve-23326]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-vcf8-7238-v74c
[cve-27919]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-gghf-vfxp-799r
[cve-30255]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-j654-3ccm-vfmm
[cve-26308]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-ghc4-35x6-crw5
[cve-26311]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-84xm-r438-86px
[cve-47774]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-22m2-hvr2-xqc8
[cve-48743]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-8phg-2h2q-jgxf
[cve-73548]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-3vhp-c83q-jqc2
[cve-73550]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-qgf6-qvhw-4hvh
[cve-73551]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-2w8w-rfw7-8gg4
[ghsa-52cx]: https://github.com/envoyproxy/envoy/security/advisories/GHSA-52cx-m73j-92f5
