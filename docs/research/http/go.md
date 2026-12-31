# net/http, x/net/http2 and fasthttp (Go)

Go's standard-library client and server, whose blocking API over a netpoller made "one goroutine per connection" the reference design, and `fasthttp`, the third-party server that shows what removing its allocations costs.

| Field          | Value                                                                                                                                                 |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language       | Go                                                                                                                                                    |
| License        | BSD-3-Clause (`golang/go`, `golang/net`), MIT (`fasthttp`)                                                                                            |
| Repository     | [golang/go][go-repo], [golang/net][xnet-repo], [valyala/fasthttp][fast-repo]                                                                          |
| Documentation  | [`net/http`][doc-nethttp], [`fasthttp`][doc-fasthttp]                                                                                                 |
| Category       | Runtime-integrated client and server library                                                                                                          |
| Checkouts read | `golang/go` `b51e97ec` (2026-12-30, 1.28 development), `golang/net` `763a1cdc` (2026-12-29), `fasthttp` `a3b67042` (2026-12-29, one day after 1.85.0) |
| Protocols      | HTTP/1.1 and HTTP/2 in `net/http`; HTTP/1.1 only in `fasthttp`                                                                                        |

> [!NOTE]
> The Go checkout is the development branch after 1.27. The unified connection pool, the idle-buffer release and the "parked" HTTP/2 serve loop described below are in that branch. No published release note covers them at the time of reading, so treat them as design evidence, not as behaviour of a released Go.

## Overview

### What it solves

`net/http` gives a Go program one `Transport` (client) and one `Server`, both usable at their zero value, both handling HTTP/1.1 and HTTP/2 behind the same `RoundTripper` and `Handler` interfaces. The caller writes blocking code. The runtime's netpoller (see [the async-io page](../async-io/go-netpoller.md)) turns a blocked read into a parked goroutine.

`fasthttp` solves a narrower problem: servers with very many small requests, where the garbage collector pays for every header map and string that `net/http` creates. Its own README opens with the restriction:

> fasthttp was designed for some high performance edge cases. **Unless** your server/client needs to handle **thousands of small to medium requests per second** and needs a consistent low millisecond response time fasthttp might not be for you. **For most cases `net/http` is much better** as it's easier to use and can handle more cases.
>
> — [`README.md`][fast-readme-not]

### Design philosophy

`net/http` prefers a small set of strict rules at the security-sensitive points over completeness. The clearest statement is in the transfer-encoding parser:

> Like nginx, we only support a single Transfer-Encoding header field, and only if set to "chunked". This is one of the most security sensitive surfaces in HTTP/1.1 due to the risk of request smuggling, so we keep it strict and simple.
>
> — [`transfer.go`][go-te-strict]

The opposite tendency shows in timeouts. Compatibility keeps almost every timeout off by default, and the issue asking for better defaults ([golang/go#24138][go-24138]) has been open since February 2018.

## How it works

**Client.** `Transport.roundTrip` asks the pool for a connection keyed by proxy, scheme, address and an HTTP/1-only flag ([`connectMethodKey`][go-key]). An HTTP/1.1 connection is a [`persistConn`][go-persistconn] with two goroutines, a read loop and a write loop, joined by channels. The write loop writes the request; the read loop parses the response and hands the body to the caller; the caller's goroutine waits on both plus its context and timers. An HTTP/2 connection has one read loop, and every request runs a goroutine that writes its own HEADERS and DATA under the connection's write mutex.

**Server.** Each accepted connection gets a goroutine that parses a request, runs the handler on the same goroutine, finishes the response, and loops. A second goroutine appears once the request body is consumed: it issues [one-byte background reads][go-bgread] so the handler's context can be cancelled when the peer disconnects. An HTTP/2 connection has a read goroutine, a serve goroutine that owns all connection state, and one goroutine per handler. Handlers talk to the serve loop through channels.

**fasthttp.** One goroutine per connection too, but taken from [a last-in, first-out worker pool][fast-workerpool], and with one pooled `RequestCtx` that holds the request, the response and every buffer. Nothing is freed; everything is reset.

## 1. Architecture & I/O boundary

The I/O boundary in both libraries is `net.Conn`: blocking `Read` and `Write` with deadlines. There is no [sans-I/O](./concepts.md#sans-io) core. `net/http` parses from a `bufio.Reader` that fills itself, so a parser may block in the middle of a line, and cancellation means closing the connection or setting a deadline in the past.

The HTTP/2 code came closest to a separable state machine: the server's serve loop is single-threaded and owns all state, and the scheduler and flow-control types do no I/O. Two facts show the cost of the boundary it does have:

- `golang.org/x/net/http2` was the source of truth and was copied into `net/http` as one generated file. As of Go 1.27 the direction is reversed: "the source of truth has moved to the standard library package net/http/internal/http2" ([`http2/README.md`][xnet-readme]), and `x/net` becomes a wrapper on new toolchains.
- The HTTP/2 client used to appear to the HTTP/1 pool as one pseudo-connection that hid a second pool. The new pool's source says what that did: "Lack of visibility into this pool causes a variety of bugs, such as connections-per-host tracking not accounting for individual HTTP/2 connections" ([`transport_pool.go`][go-pool-entry]).

**For the D design:** a goroutine blocked in `Read` needs a buffer for as long as the connection is idle. Go now works around that twice, with a one-byte wait for HTTP/1 and a parked serve loop for HTTP/2 (section 6). A completion-based reader has the same problem in a stronger form, because the buffer is owned by the kernel while the operation is in flight.

## 2. HTTP/1.1 parsing & framing

The parser is line-oriented: `textproto.Reader` reads a line, splits at the first colon, canonicalises the key and appends to a `map[string][]string`. It uses no vector instructions. Field names are checked against [a 128-bit token bitmap][go-tokenbitmap].

**Leniency.** Header lines may end in a bare LF, and obsolete line folding is still [accepted and joined][go-obsfold]. The chunk-size line may not: [`readChunkLine`][go-chunkline] rejects a bare LF, because lenient chunk lines were a smuggling vector (CVE-2025-22871, [GO-2025-3563][vuln-3563]). The distinction is deliberate. A lenient header terminator changes nothing about where the body ends; a lenient chunk terminator does.

**[Body length](./concepts.md#message-framing)** is decided in one function, [`determineBodyLength`][go-bodylen]:

| Input                                         | `net/http` server                                 | `fasthttp` server                                                       |
| --------------------------------------------- | ------------------------------------------------- | ----------------------------------------------------------------------- |
| `Transfer-Encoding: chunked` + Content-Length | chunked wins, connection [closes after][go-clte]  | chunked wins, connection [closes after][fast-clte]                      |
| Two identical Content-Length fields           | collapsed to one                                  | rejected                                                                |
| Two different Content-Length fields           | rejected                                          | rejected                                                                |
| Any other transfer coding                     | [501][go-501]                                     | rejected, except `identity`                                             |
| Transfer-Encoding on HTTP/1.0                 | ignored, connection closes                        | rejected                                                                |
| Chunk extension                               | stripped unparsed, charged to the overhead budget | [charged to the same 16 KiB budget][fast-chunk]                         |
| Bare LF in the header block                   | accepted                                          | accepted inside; the block must end in CRLF CRLF since [1.81][fast-181] |

**Chunk overhead.** The reader does not cap an extension's length alone. It keeps a running [excess counter][go-excess]: each chunk may spend 16 bytes plus twice its data length on framing, and the connection fails when the accumulated excess passes 16 KiB. That accepts a legitimate one-byte-at-a-time stream and rejects a peer that sends long extensions on tiny chunks (CVE-2023-39326, [GO-2023-2382][vuln-2382], where a handler that did not read the body could make the server read about 1 GiB).

**Trailers.** Keys that affect framing are [refused][go-trailerkeys], and the whole trailer block must fit in the `bufio` buffer ([about 4 KiB][go-trailerbuf]). `fasthttp` used to merge [trailers](./concepts.md#trailers) into the headers; 1.83.0 [separated them][fast-183] because a proxy behind it could be fed headers after it had made its access decision.

**CONNECT** is the most recent source of desynchronisation. After any CONNECT, even a rejected one, the client [disables reuse][go-connect-noreuse] ([GO-2026-6605][vuln-6605]); the mirrored server bug is [GO-2026-6613][vuln-6613]. Both were fixed in October 2026, in code that is more than ten years old.

## 3. HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

**Constants.** Client and server choose very different windows:

| Setting                                 | Client                      | Server                       |
| --------------------------------------- | --------------------------- | ---------------------------- |
| Connection receive window               | [1 GiB][go-h2-client-const] | [1 MiB][go-h2-config]        |
| Stream receive window                   | [4 MiB][go-h2-client-const] | [1 MiB][go-h2-config]        |
| Streams assumed before SETTINGS arrives | [100][go-h2-client-const]   | n/a                          |
| Streams if the peer sets no limit       | [1000][go-h2-client-const]  | n/a                          |
| Streams advertised                      | n/a                         | [250][go-h2-server-const]    |
| Largest frame accepted                  | 16 KiB                      | [1 MiB][go-h2-maxframe]      |
| Queued control frames before closing    | n/a                         | [10 000][go-h2-server-const] |

The client's connection window is effectively unlimited, so its [flow control](./concepts.md#flow-control) is per stream only: 100 slow readers can hold 400 MiB. A client meant to be allocation-bounded cannot copy that.

**Window refunds** are batched. [`inflow`][go-inflow] returns credit only when at least 4 KiB is pending and the amount is at least as large as the window still held by the peer, which avoids one WINDOW_UPDATE for each small read.

**Outbound windows are stored relative to the initial window.** A stream holds [`delta`, "the difference between the stream's flow control window and the connection's initial window size"][go-outflow], so a changed `SETTINGS_INITIAL_WINDOW_SIZE` is one assignment instead of a walk over all streams. A peer that alternated the setting could otherwise buy O(streams) work for a 6-byte setting ([GO-2026-6611][vuln-6611], CVE-2026-78669).

**[Scheduling](./concepts.md#stream-priority).** The server tells the peer it ignores RFC 7540 priorities and by default runs [an RFC 9218 scheduler][go-9218] (from [Go 1.27][go127]): eight urgency levels, each with one incremental and one non-incremental ring. When an urgency has both kinds waiting it alternates between them so neither starves. Once a request on the connection carries `Via`, `Forwarded` or `X-Forwarded-For`, the server [stops honouring client priorities][go-9218-via] on it and uses the default urgency with incremental delivery, because that connection carries unrelated users. `DisableClientPriority` selects [round robin][go-sched-pick].

**Request bodies** are sent by the request's own goroutine, which [flushes after every DATA frame][go-writebody]. A final response with status above 299 [aborts the upload][go-abort-upload].

**HPACK.** Encoder and decoder share [one table type][go-hpack-table], a slice of entries addressed by an insertion counter plus two lookup maps. Only the encoder searches, so the maps are built on the first search and a decoder never pays for them. `net/http` never sets the `Sensitive` flag, so it [emits no never-indexed literals][go-hpack-index], even for `Authorization`. The dynamic-table size must change on the writer's side of the connection: applying it when the SETTINGS frame is read raced with an encoder in the middle of a block, and the fix [defers it][go-table-defer] ([GO-2026-6617][vuln-6617]).

**No server push, no h2c upgrade.** [Go 1.24][go124] added unencrypted HTTP/2 with prior knowledge and no `Upgrade: h2c` path. The older `x/net` h2c handler had a smuggling bug of its own ([GO-2023-1495][vuln-1495]).

## 4. TLS & ALPN

TLS is `crypto/tls`, a sibling package in the same repository; there is no abstraction to swap it. [`addTLS`][go-addtls] runs the handshake under `TLSHandshakeTimeout`, and the [ALPN](./concepts.md#alpn) result selects the protocol.

Two pool rules follow from ALPN, because the protocol is unknown until the handshake ends:

- While HTTP/2 is possible for an `https` target, the pool [coalesces dials][go-coalesce]: ten simultaneous first requests produce one handshake and share the resulting connection.
- When a dial returns an HTTP/1.1 connection, the entry [clears the flag][go-coalesce-clear], and later requests dial in parallel.

A proxied connection [never uses HTTP/2][go-onlyh1] unless configured otherwise, and the plaintext CONNECT exchange has a one-minute cap. The pool key contains the proxy, and still one bug pooled an HTTP/2 connection to an HTTPS proxy under the target's authority ([GO-2026-7049][vuln-7049], December 2026). The key must name the party at the far end of the TLS session.

On the server, `ServeTLS` bounds the handshake by [the smallest positive of the read, header and write timeouts][go-tlstimeout], so with none set the handshake is unbounded.

## 5. Connection lifecycle (pool, DNS, timeouts, retries, shutdown)

**[Pool](./concepts.md#connection-pool).** The new [`clientConnPool`][go-pool] is one structure for HTTP/1, 2 and 3:

- One mutex guards everything, and "should never be held during blocking operations (such as dials or closing a net.Conn)".
- A connection is in one of six [states][go-pool-states]: broken, idle, active, exclusive, draining, or alternate. Draining connections do not count against `MaxConnsPerHost`.
- A mutation only marks the entry dirty. On unlock, [one reconcile function][go-reconcile] matches waiters to available connections and starts dials, and then the global idle list is trimmed to `MaxIdleConns` from its least recently used end. State transitions therefore never call each other.
- A waiting request sits in two lists at once: waiting for any connection, and having a dial in progress. Whichever completes first wins, and a dial that loses still [joins the pool][go-dialdone]. The dial's context is [detached from the request's][go-reconcile], so a cancelled request does not waste a handshake.
- [Selection][go-pick] takes the most recently used connection, which lets the rest age out. It compares wall-clock time, not monotonic time, so a connection cached before a laptop slept is discarded.

The defaults are 100 idle connections in total, [**2** per host][go-maxidleperhost], no limit on open connections, and 90 seconds idle. The per-host value of 2 is the usual surprise under load: a burst of 50 requests to one HTTP/1.1 host opens 50 connections and then closes 48.

**DNS and [Happy Eyeballs](./concepts.md#happy-eyeballs).** `net.Dialer` splits addresses into the family of the first result and the other one, tries addresses inside a family one after another, and starts the second family after [300 ms][go-fallback] or on failure. That is two racing lists, not RFC 8305's staggered attempt per address. The pool does not re-resolve while a connection stays in use.

**Timeouts.** Every knob, with the value in `DefaultTransport` or a zero `Server`:

| Knob                                                                     | Default                                              |
| ------------------------------------------------------------------------ | ---------------------------------------------------- |
| Dial                                                                     | [30 s][go-deftransport]                              |
| TLS handshake (client)                                                   | [10 s][go-deftransport]                              |
| `ExpectContinueTimeout`                                                  | [1 s][go-deftransport], then the body is sent anyway |
| `IdleConnTimeout`                                                        | [90 s][go-deftransport]                              |
| `ResponseHeaderTimeout`                                                  | off                                                  |
| `Client.Timeout` (whole exchange)                                        | off                                                  |
| HTTP/2 `SendPingTimeout`, `WriteByteTimeout`                             | [off][go-h2-config]                                  |
| Server `ReadTimeout`, `ReadHeaderTimeout`, `WriteTimeout`, `IdleTimeout` | [off][go-srv-timeouts]                               |
| HTTP/2 server preface, first SETTINGS                                    | [10 s, 2 s][go-h2-server-const]                      |
| TCP keep-alive idle, interval, count                                     | [15 s, 15 s, 9][go-keepalive]                        |

The consequences are documented incidents. Cloudflare's advice begins "A zero/default http.Server … comes with no timeouts. You don't want that" ([exposing Go on the Internet][cf-expose]). A Kubernetes kubelet [stayed stuck on a dead HTTP/2 connection][k8s-87615] after a network failure, because HTTP/2 kept every new request on the same connection and nothing probed it; the upstream issue about dead HTTP/2 connections [remains open][go-39337]. The ping knob fixes it and is off.

Go's answer to cancelled requests on an unresponsive HTTP/2 connection is worth copying: an RST_STREAM is [bundled with a PING][go-h2-reset], and until the PING is acknowledged the reset stream [keeps its concurrency slot][go-h2-pending]. A dead connection then fills up and stops receiving new requests, with no timer. The workaround beside it is a warning: gRPC peers count PINGs and close connections that send too many ([golang/go#70575][go-70575]).

**[Retries](./concepts.md#replay-and-retry).** [`shouldRetryRequest`][go-retry] is a decision list in order of certainty:

1. Stop after six retries.
2. The server never processed the request (GOAWAY with a lower last stream id, REFUSED_STREAM): retry, on any connection and for any method, with exponential backoff if flagged.
3. The connection was fresh: do not retry. "There's no reason the server should've hung up on us."
4. Nothing was written: retry if the body is empty or can be produced again.
5. The request is not replayable: do not retry. Replayable means GET, HEAD, OPTIONS, TRACE or QUERY, or [an `Idempotency-Key` or `X-Idempotency-Key` header][go-replayable], and no body or a `GetBody` callback.
6. The first response byte could not be read, or the server closed an idle connection: retry.

The `Transport` thus retries without being asked, and an `Idempotency-Key` header changes transport behaviour. PUT and DELETE are [idempotent in RFC 9110](./concepts.md#safe-and-idempotent-methods) and are not retried.

**100-continue** needs the most care of any small feature. If a final status arrives instead of 100, the server may still expect the body, so there are two correct choices and the client [makes one explicitly][go-100]: send the body although nobody wants it and keep the connection, or skip it and close. Doing neither poisoned the connection for the next request ([GO-2024-2963][vuln-2963]).

**Body draining.** From [Go 1.27][go127], closing an unread HTTP/1 response body drains up to [256 KiB or 50 ms][go-drain] and keeps the connection if it reaches the end. The server does the mirror image with [256 KiB][go-srv-postread] of unread request body, and then waits [500 ms][go-rstdelay] after half-closing before the final close, so that a reset does not destroy the response in flight.

**[Shutdown](./concepts.md#graceful-shutdown).** `Server.Shutdown` closes listeners, closes idle connections and [polls][go-shutdown] from 1 ms, doubling up to 500 ms, until no connection is active. A connection that has sent nothing for [five seconds][go-statenew] counts as idle. HTTP/2 connections get a GOAWAY and finish their open streams. After a GOAWAY that carries an error the server [waits one second][go-h2-goaway] before closing, for the same reason as the half-close delay: unread bytes in the receive buffer would turn the close into a reset and destroy the GOAWAY. Hijacked connections are the caller's problem.

## 6. Memory, buffers & backpressure

An HTTP/1 server connection has a 4 KiB reader and a 4 KiB writer from `sync.Pool`s. The development branch [releases both while idle][go-idlebufs]: it waits 50 ms with buffers attached, so a busy connection never pays, and then waits holding a one-byte buffer. For HTTP/2 the read loop hands [frame buffers over 1024 bytes back to a pool][go-h2-framebuf] before it blocks for the next frame, and the serve goroutine [parks][go-park], leaving one goroutine for an idle connection.

`fasthttp` measured the same change. Version 1.84.0 waits for readability without buffers and [reports][fast-184] 1.1 KB instead of 23.2 KB of heap for each idle connection, and at 1,024 connections 68,033 instead of 52,552 requests per second. The figures are the maintainers' and were not reproduced here.

[Backpressure](./concepts.md#backpressure) in HTTP/1 is the blocked goroutine: a caller that does not read the body stops the read loop, and TCP does the rest. In HTTP/2 the client's 4 MiB stream window is real buffering: received DATA is copied into [pooled chunks of 1 to 16 KiB][go-databuffer] before the reader sees it.

Header memory is bounded by bytes, 1 MiB on the server and 10 MiB on the client. Bytes received are not bytes allocated: every field costs map and slice overhead, so 1.27 added `MaxHeaderValueCount`, [500 by default][go-valuecount].

## 7. Limits & hardening

| Limit                          | `net/http`                           | `fasthttp`                             |
| ------------------------------ | ------------------------------------ | -------------------------------------- |
| Request header bytes           | [1 MiB][go-maxheader] (+4 KiB slack) | [the read buffer][fast-readbuf], 4 KiB |
| Response header bytes (client) | [10 MiB][go-respheader]              | the read buffer, 4 KiB                 |
| Header field count             | [500][go-valuecount]                 | none found                             |
| Request body                   | none (`MaxBytesReader` per handler)  | [4 MiB][fast-maxbody]                  |
| Concurrent connections         | none                                 | [262 144][fast-concurrency]            |
| Client connections per host    | none                                 | [512][fast-maxconns]                   |
| Client idle connection         | 90 s                                 | [10 s][fast-idle]                      |
| Redirects                      | [10][go-redirects]                   | [16][fast-redirects]                   |
| Request timeouts               | none                                 | none                                   |

`fasthttp`'s header limit is its buffer size, because parsed fields are slices of that buffer. It is the simplest bound in this survey, and it returns an error for cookies that other servers accept.

Vulnerabilities that changed the code, from the [Go vulnerability database][vulndb]:

| Report                                       | Problem                                                       | What the code does now                                                                   |
| -------------------------------------------- | ------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| [GO-2022-0288][vuln-0288]                    | Unbounded cache of canonicalised HTTP/2 header names          | [Caps the cache by bytes][go-canoncache]                                                 |
| [GO-2023-1571][vuln-1571]                    | HPACK decoding of partial fields costs quadratic CPU          | Strings stay [undecoded][go-hpack-undec] until the whole field has arrived               |
| [GO-2023-2102][vuln-2102]                    | [Rapid reset](./security.md) (CVE-2023-39325)                 | [Handlers running are bounded][go-schedhandler]; the queue is bounded at four times that |
| [GO-2023-2382][vuln-2382]                    | Chunk extensions as amplification                             | [Excess counter][go-excess]                                                              |
| [GO-2024-2687][vuln-2687]                    | CONTINUATION flood (CVE-2023-45288)                           | [Header block abandoned][go-readmeta] at twice the remaining budget, connection closed   |
| [GO-2024-2963][vuln-2963]                    | 100-continue left the client connection in an invalid state   | [Body sent, or connection closed][go-100]                                                |
| [GO-2025-3563][vuln-3563]                    | Bare LF in chunk-size lines                                   | [Rejected][go-chunkline]                                                                 |
| [GO-2026-4918][vuln-4918]                    | Client loops forever when a server sets `MAX_FRAME_SIZE` to 0 | [Range-checked][go-setvalid] like every other setting                                    |
| [GO-2026-6605][vuln-6605], [6613][vuln-6613] | Desynchronisation after CONNECT, client and server            | Reuse disabled                                                                           |
| [GO-2026-6611][vuln-6611], [6612][vuln-6612] | Initial-window churn; double refund of flow credit            | [Relative windows][go-outflow]                                                           |

Two shapes recur. The first is work bought with cheap frames, and the durable fix bounded the _resource_ (running handlers, bytes of overhead, queued control frames) instead of counting the frame. The rapid-reset fix is the model: it counts handlers that have not returned, so it does not care who sent the reset, and the later variant in which the server is provoked into resetting ([security page](./security.md)) meets the same bound. A SETTINGS frame with [more than 100 entries or duplicates][go-settings100] is now simply an error. The second shape is a connection reused when its framing state was uncertain.

`fasthttp` is outside this feedback loop. [`SECURITY.md`][fast-security] says it does not usually request CVE identifiers, so fixes appear only in release notes. Recent examples: [1.83.0][fast-183] fixed its `net/http` adaptor, which let a recycled buffer stay referenced by an HTTP/2 HPACK table and could leak one client's authorization header to another; [1.80.0][fast-180] fixed a desynchronisation in `SkipBody`; [1.85.0][fast-185] stopped the client reusing connections with leftover bytes.

## 8. Performance techniques

`net/http` optimises where a profile justified it: pooled `bufio` buffers, a fast path in the pool that skips the waiter lists, interned common header names. The request writer still formats its first line with [`fmt.Fprintf`][go-fprintf].

`fasthttp` gets its speed from four decisions:

1. **Reset instead of free.** `RequestCtx`, `Request`, `Response` and buffers live in pools and are reused. The README's own table shows 0 allocations per request against 36 for `net/http`, at 2,733 ns against 15,327 ns ([one core, one request per connection][fast-bench]); it was not re-measured here, and it predates current versions of both.
2. **`[]byte` slices into the read buffer** instead of strings and maps. Header storage is a flat array of key and value slices whose capacity survives reset; lookup is a linear scan.
3. **Known fields are parsed into struct members** during the scan (host, content type, content length, user agent, connection).
4. **Eight-byte word tricks** in [`swar.go`][fast-swar] test for control characters and canonicalise names without assembly. The [release notes for 1.84.0][fast-184] give 16.0% off request-header parsing and 17.4% off response-header parsing.

The often-repeated reason, "lazily parsed headers", is out of date: [`parseHeaders`][fast-parseheaders] now walks and validates every field as it arrives. Only [cookies][fast-cookies] and query arguments are lazy.

The price is in the contract:

> _VERY IMPORTANT!_ Fasthttp disallows holding references to RequestCtx or to its' members after returning from RequestHandler. Otherwise data races are inevitable.
>
> — [`README.md`][fast-readme-refs] (links removed)

Go cannot check that rule. `TimeoutError` exists because a handler that times out still holds the context, and the README lists it among its "band aids".

## 9. Lessons for `sparkles:http`

1. **Build one pool for both protocols, with a reconcile step.** Go shipped two nested pools for a decade and has now replaced them. States, a dirty list, one reconcile function and no blocking under the lock fit a one-loop-per-thread design directly; there the mutex disappears.
2. **Detach the dial from the request.** A cancelled request should leave its handshake running for the next one. In structured concurrency that dial needs an owner: the pool's scope, not the request's.
3. **Coalesce dials until ALPN has answered**, then remember the answer for the origin.
4. **Model the retry decision as a value.** Each failure path should yield "not processed", "nothing written", "no response byte" or "unknown", and a pure function should combine it with the method and body. Backoff and count belong to the same function so `SimNet` can test the whole table.
5. **Make every timeout finite by default.** The Go knobs are right; the zeros are the incident generator. HTTP/2 keep-alive PINGs or the RST-plus-PING scheme must be on, because multiplexing concentrates every request on the one dead connection.
6. **Bound the resource, not the frame.** Count running handlers, overhead bytes and queued control bytes.
7. **Store stream send windows as a difference from the connection's initial window.** It is free to do on day one.
8. **Treat reuse as something to prove.** After CONNECT, after an unfinished 100-continue, after both length headers, after an early response: close, or finish the exchange exactly. Most of the client-side reports above are a connection reused in an assumed state.
9. **Do not hold a buffer on an idle connection.** Go does it with a one-byte read. On `io_uring` the equivalents are a poll operation or a receive from a provided-buffer group; both let the buffer be chosen when data exists.
10. **Slices into a pooled buffer are the right representation, and D can check them.** `fasthttp` documents the lifetime in capital letters; `scope` and `-preview=dip1000` can enforce it at compile time, and the owned-buffer verbs already make the transfer explicit.
11. **Header limits need a count as well as a byte total.**

## Strengths

- Blocking style gives simple handlers, and backpressure follows from it.
- Framing rules are strict where smuggling happens, and each rule has a comment that states why.
- Retry classification separates "not processed" from "unknown".
- The HTTP/2 server bounds resources, which made it robust against later variants of rapid reset.
- A machine-readable vulnerability database links each report to the fixed versions.

## Weaknesses

- Server and client timeouts are off by default.
- Two idle connections per host causes connection churn under HTTP/1.1 load.
- One goroutine and stack for each idle connection, and a map entry for each header.
- No I/O-free core: parsing and pooling cannot be tested without a `net.Conn`, or used on another I/O model.
- A client HTTP/2 connection window of 1 GiB leaves memory bounded only by streams times 4 MiB.
- `fasthttp` has no HTTP/2, relies on an unchecked lifetime rule, and fixes security bugs without identifiers.

## Key design decisions and trade-offs

| Decision                                          | Rationale                                               | Trade-off                                                                       |
| ------------------------------------------------- | ------------------------------------------------------- | ------------------------------------------------------------------------------- |
| One goroutine per connection, blocking parser     | Straight-line code; the runtime multiplexes             | Stack and buffers for idle connections; needs explicit release code             |
| Zero-value `Server` and `Client` with no timeouts | Compatibility; long-lived streams keep working          | Slow-peer exhaustion and stuck clients are the default                          |
| Transparent retry of idempotent requests          | Hides the race with a server closing an idle connection | Requests may run twice; a header changes transport behaviour                    |
| One pool, dirty list, reconcile                   | One place enforces the limits; no recursive transitions | A single lock for all hosts                                                     |
| Dial outlives the request                         | A handshake is not wasted                               | Connections open that nobody asked for                                          |
| Ignore RFC 7540 priorities, implement RFC 9218    | Eight levels are bounded state; the tree was unbounded  | Older clients get the default urgency                                           |
| `fasthttp`: recycle everything, expose `[]byte`   | No allocation per request                               | Use-after-reset data races and cross-client leaks                               |
| `fasthttp`: header limit equals the read buffer   | Fields are slices of one contiguous buffer              | Large cookies fail; raising the limit raises memory for every active connection |

## Sources

- `golang/go` at `b51e97ec`: `src/net/http`, `src/net/http/internal`, `src/net/http/internal/http2`, `src/net/textproto`, `src/net`.
- `golang/net` at `763a1cdc`: `http2/README.md`, `http2/hpack`.
- `valyala/fasthttp` at `a3b67042`, and its GitHub release notes.
- Release notes for [Go 1.24][go124], [1.26][go126] and [1.27][go127]; the [Go vulnerability database][vulndb].
- Issues [golang/go#24138][go-24138], [#39337][go-39337], [#70575][go-70575] and [kubernetes#87615][k8s-87615]; Cloudflare on [server exposure][cf-expose] and [timeouts][cf-timeouts].

<!-- References -->

[go-repo]: https://github.com/golang/go
[xnet-repo]: https://github.com/golang/net
[fast-repo]: https://github.com/valyala/fasthttp
[doc-nethttp]: https://pkg.go.dev/net/http
[doc-fasthttp]: https://pkg.go.dev/github.com/valyala/fasthttp
[fast-readme-not]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/README.md#L11
[go-te-strict]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transfer.go#L635-L638
[go-24138]: https://github.com/golang/go/issues/24138
[go-39337]: https://github.com/golang/go/issues/39337
[go-70575]: https://github.com/golang/go/issues/70575
[k8s-87615]: https://github.com/kubernetes/kubernetes/issues/87615
[cf-expose]: https://blog.cloudflare.com/exposing-go-on-the-internet/
[cf-timeouts]: https://blog.cloudflare.com/the-complete-guide-to-golang-net-http-timeouts/
[go-key]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L1632-L1671
[go-persistconn]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L1684-L1720
[go-bgread]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L735-L787
[fast-workerpool]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/workerpool.go
[xnet-readme]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/README.md
[go-pool-entry]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L126-L159
[go-tokenbitmap]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/textproto/reader.go#L693-L719
[go-obsfold]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/textproto/reader.go#L131-L190
[go-chunkline]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/chunked.go#L155-L184
[go-bodylen]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transfer.go#L610-L783
[go-clte]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transfer.go#L719-L731
[fast-clte]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/header.go#L5060-L5066
[go-501]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L2175-L2210
[fast-181]: https://github.com/valyala/fasthttp/releases/tag/v1.81.0
[go-excess]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/chunked.go#L63-L82
[go-trailerkeys]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transfer.go#L835-L841
[go-trailerbuf]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transfer.go#L1007-L1017
[fast-183]: https://github.com/valyala/fasthttp/releases/tag/v1.83.0
[fast-184]: https://github.com/valyala/fasthttp/releases/tag/v1.84.0
[fast-185]: https://github.com/valyala/fasthttp/releases/tag/v1.85.0
[fast-180]: https://github.com/valyala/fasthttp/releases/tag/v1.80.0
[go-connect-noreuse]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L1944-L1953
[go-h2-client-const]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L36-L55
[go-h2-server-const]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L49-L59
[go-h2-config]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/config.go#L43-L69
[go-h2-maxframe]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/http2.go#L84
[go-inflow]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/flow.go#L36-L56
[go-outflow]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/flow.go#L80-L153
[go-9218]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/writesched_priority_rfc9218.go
[go-sched-pick]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L312-L317
[go-writebody]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L1533-L1541
[go-abort-upload]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L809-L820
[go-hpack-index]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/encode.go#L140
[go-table-defer]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L1435-L1444
[go124]: https://go.dev/doc/go1.24
[go126]: https://go.dev/doc/go1.26
[go127]: https://go.dev/doc/go1.27
[go-addtls]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L1223-L1270
[go-coalesce]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L386-L396
[go-coalesce-clear]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L825-L829
[go-onlyh1]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L1370
[go-tlstimeout]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1052-L1067
[go-pool]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L16-L58
[go-pool-states]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L60-L90
[go-reconcile]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L235-L294
[go-dialdone]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L775-L868
[go-pick]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport_pool.go#L714-L769
[go-maxidleperhost]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L59-L61
[go-fallback]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L295-L301
[go-deftransport]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L47-L58
[go-srv-timeouts]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L3258-L3287
[go-keepalive]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L17-L27
[go-h2-reset]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L1251-L1283
[go-h2-pending]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/transport.go#L141-L157
[go-retry]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L827-L884
[go-replayable]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/request.go#L1820-L1834
[go-100]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L2158-L2176
[go-drain]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L1826-L1857
[go-srv-postread]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1247
[go-rstdelay]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1897-L1949
[go-shutdown]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L3445-L3520
[go-statenew]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L3541-L3546
[go-h2-goaway]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L1598-L1614
[go-idlebufs]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L2284-L2331
[go-h2-framebuf]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/frame.go#L533-L588
[go-park]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L951-L1056
[go-databuffer]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/databuffer.go
[go-valuecount]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1024-L1027
[go-maxheader]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1019-L1045
[go-respheader]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L327-L332
[fast-readbuf]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/server.go#L286
[fast-maxbody]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/server.go#L2842-L2846
[fast-concurrency]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/server.go#L2479
[fast-maxconns]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/client.go#L741
[fast-idle]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/client.go#L745
[fast-redirects]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/client.go#L1300
[go-redirects]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/client.go#L839
[vulndb]: https://pkg.go.dev/vuln/
[go-canoncache]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L710-L736
[go-schedhandler]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L2553-L2572
[go-readmeta]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/frame.go#L1842-L1985
[go-settings100]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L1917-L1922
[fast-security]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/SECURITY.md
[go-fprintf]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/request.go#L784-L790
[fast-bench]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/README.md#L55-L77
[fast-swar]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/swar.go
[fast-parseheaders]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/header.go#L4886-L5073
[fast-cookies]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/header.go#L5075-L5088
[fast-readme-refs]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/README.md#L408-L413
[vuln-3563]: https://pkg.go.dev/vuln/GO-2025-3563
[vuln-2382]: https://pkg.go.dev/vuln/GO-2023-2382
[vuln-6605]: https://pkg.go.dev/vuln/GO-2026-6605
[vuln-6613]: https://pkg.go.dev/vuln/GO-2026-6613
[vuln-6611]: https://pkg.go.dev/vuln/GO-2026-6611
[vuln-6612]: https://pkg.go.dev/vuln/GO-2026-6612
[vuln-6617]: https://pkg.go.dev/vuln/GO-2026-6617
[vuln-1495]: https://pkg.go.dev/vuln/GO-2023-1495
[vuln-7049]: https://pkg.go.dev/vuln/GO-2026-7049
[vuln-2963]: https://pkg.go.dev/vuln/GO-2024-2963
[vuln-0288]: https://pkg.go.dev/vuln/GO-2022-0288
[vuln-1571]: https://pkg.go.dev/vuln/GO-2023-1571
[vuln-2102]: https://pkg.go.dev/vuln/GO-2023-2102
[vuln-2687]: https://pkg.go.dev/vuln/GO-2024-2687
[vuln-4918]: https://pkg.go.dev/vuln/GO-2026-4918
[go-9218-via]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/frame.go#L1786-L1801
[go-hpack-table]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/tables.go#L13-L50
[fast-chunk]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/http.go#L4125-L4200
[go-hpack-undec]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/hpack/hpack.go#L355-L400
[go-setvalid]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/http2.go#L151-L154
