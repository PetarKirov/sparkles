# Netty and the JDK HttpClient (Java)

Two opposite shapes on one runtime: Netty is a toolkit of codecs that leaves every policy to the caller, and `java.net.http.HttpClient` is a finished client that exposes almost no policy at all.

| Field          | Value                                                                                                                    |
| -------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Language       | Java, with C behind JNI for Netty's native transports and TLS                                                            |
| License        | Netty: Apache-2.0. OpenJDK: GPL-2.0 with the Classpath Exception                                                         |
| Repository     | [netty/netty][netty-repo], [openjdk/jdk][jdk-repo]                                                                       |
| Documentation  | [Netty user guide][doc-netty], [reference-counted objects][doc-refcnt], [`java.net.http` properties][j-props]            |
| Category       | Managed-runtime protocol toolkit; platform client                                                                        |
| Checkouts read | `netty/netty` `715c7f86` (2026-12-30, 4.2.23.Final-SNAPSHOT), `openjdk/jdk` `c35f7417` (2026-11-23, JDK 28 early access) |
| Executed       | OpenJDK 21.0.10 and 25.0.4.1 against a raw-socket server, for the connection window size                                 |

## Overview

### What it solves

Netty turns socket events into typed messages. Its HTTP packages are handlers in a per-connection pipeline: a decoder emits a message head, then content pieces, then a last piece. There is no server, no router, no origin-keyed client pool and no retry logic. Other projects build those. Netty's value to this survey is its position under them: the same decoder sits behind proxies, application servers and RPC stacks, so its advisory list is one of the longest records of what goes wrong in HTTP parsing.

The JDK client covers the other end. One `HttpClient` object owns a selector thread, an HTTP/1.1 pool, an HTTP/2 connection map and the retry loop. Its public API states what happens to a body, through reactive-streams interfaces, and little else. Everything numeric is a system property ([`module-info.java`][j-props]).

### Design philosophy

Netty states the consequence of being only a codec in the comment that explains why it rejects a request carrying both `Content-Length` and `Transfer-Encoding` ([`HttpObjectDecoder.java`][n-clte]):

> Since Netty itself cannot track the request/response pairing, it cannot guarantee that the connection is closed immediately after the response is sent. As such, it is safer to immediately reject the request.

This is the limit of a pure parser. [RFC 9112 section 6.1][rfc9112-6.1] permits a server to process such a message by `Transfer-Encoding` alone, on the condition that it closes the connection afterwards. A layer that cannot enforce the condition may not take the permission.

The JDK client's philosophy is the reverse: the user hands over a publisher for the request and a subscriber for the response, and the client promises to respect demand. The price is that the promise must survive every thread hand-off inside the client.

## How it works

**Netty, inbound.** The event loop reads bytes into a pooled `ByteBuf`. `HttpObjectDecoder` accumulates them and runs a `switch` over an explicit state ([`HttpObjectDecoder.java`][n-decode]):

```text
SKIP_CONTROL_CHARS -> READ_INITIAL -> READ_HEADER -+-> READ_FIXED_LENGTH_CONTENT
                                                   +-> READ_VARIABLE_LENGTH_CONTENT
                                                   +-> READ_CHUNK_SIZE -> READ_CHUNKED_CONTENT
                                                   |      ^------- READ_CHUNK_DELIMITER <-+
                                                   |      +-> READ_CHUNK_FOOTER
any state -> BAD_MESSAGE (discard until disconnect)     101 -> UPGRADED (pass through)
```

Each step either consumes input and emits an object, or returns and waits for more bytes. Body pieces are `readRetainedSlice` views of the receive buffer: no copy, one reference count.

**JDK, request.** `MultiExchange` is the retry and redirect loop. Each attempt is an `Exchange`, which picks an `ExchangeImpl`: `Http1Exchange` or an HTTP/2 `Stream`. Below them a `FlowTube` publishes socket reads and subscribes to socket writes, with TLS spliced in as a pair of subscribers ([`FlowTube.java`][j-flowtube], [`SSLFlowDelegate.java`][j-ssl]). Every stage runs in a `SequentialScheduler`, a five-flag atomic state machine that guarantees one runner at a time and turns recursion into iteration ([`SequentialScheduler.java`][j-seq]).

## Architecture & I/O boundary

Netty's HTTP/1.1 decoder performs no I/O of its own, but it is not a function from bytes to events either. It extends `ByteToMessageDecoder`, reads its accumulation buffer from the superclass and reports through the channel pipeline. Its tests drive it through `EmbeddedChannel`, a fake channel that captures output. That makes it [sans-I/O](./concepts.md#sans-io) in effect, at the cost of dragging the pipeline model everywhere.

HTTP/2 shows where the pipeline model strains. `Http2FrameCodec` handles the connection. `Http2MultiplexHandler` then invents a **child channel per stream**, with its own pipeline, so that HTTP/1.1-style handlers can run on a stream. The child has to imitate a socket: writability, read loops, close, half-close, event ordering. `AbstractHttp2StreamChannel` is more than 1,200 lines of that imitation, and its comments cite bugs. One case: a `WINDOW_UPDATE` was written while no read loop was running to flush it, so "an unflushed frame here can stall the remote peer forever" ([`AbstractHttp2StreamChannel.java`][n-stall]).

The [io_uring](../async-io/io-uring/index.md) transport sits below the codecs, which do not change. Reading it as a completion-based design:

| Aspect            | What the transport does                                                                                                                                                                                                                             |
| ----------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Buffer in an op   | The channel's `readBuffer` field owns the buffer while `RECV` is in flight; completion takes it back and a cancelled read releases it ([`AbstractIoUringStreamChannel.java`][n-uring-recv])                                                         |
| Kernel-picked     | A buffer ring is opt-in per channel. A completion yields a retained slice of the ring entry. With incremental consumption the entry stays posted and the next read continues in it ([`IoUringBufferRing.java`][n-ring-use])                         |
| Ring exhausted    | `ENOBUFS` first grows the ring. If it cannot grow, a user event reports the exhaustion. The read is re-submitted either way ([same file][n-uring-nobufs])                                                                                           |
| Multishot receive | On by default when the kernel supports it, but only together with a buffer ring ([`IoUring.java`][n-uring-flags])                                                                                                                                   |
| Receive bundles   | Supported, **disabled by default** because of "a know kernel bug" ([same file][n-uring-flags])                                                                                                                                                      |
| Zero-copy send    | Off by default. A per-channel byte threshold enables it. The buffer stays retained until the second completion, in a table indexed by operation id ([`IoUringSocketChannelConfig.java`][n-zc-config], [`PendingZeroCopyWrites.java`][n-zc-pending]) |

The JDK client is not sans-I/O. Its parsers consume `ByteBuffer`s but live inside the flow classes. One selector thread serves the whole client and also performs HPACK decoding for every connection ([`Http2Connection.java`][j-h2-doc]).

## HTTP/1.1 parsing & framing

**Netty's current rules** are the end of a long series of tightenings. For [message framing](./concepts.md#message-framing):

- `Content-Length` with `Transfer-Encoding: chunked` throws ([`HttpObjectDecoder.java`][n-clte-code]).
- `Transfer-Encoding` in a message that is not HTTP/1.1 is rejected. So is a request whose final coding is not `chunked`, and `chunked` applied twice ([`HttpObjectDecoder.java`][n-te-rules], [`isLastTransferEncodingChunked`][n-te-last]).
- A line must end in CR LF. After chunk data the same two bytes are required ([`HttpObjectDecoder.java`][n-crlf]).
- Chunk extensions are not skipped. They are run through a complete state machine for the [RFC 9112 section 7.1.1][rfc9112-7.1.1] grammar, quoted strings included ([`HttpChunkLineValidatingByteProcessor.java`][n-chunkline]).
- A malformed message is a value, not an exception to the application: the decoder emits a message whose `DecoderResult` is a failure, moves to `BAD_MESSAGE` and discards all further input ([`invalidMessage`][n-invalid]).

One subtle rule concerns `Expect: 100-continue`. When the server refuses, it would like to reset the decoder and parse the next request. But the client may already have sent the body. Resetting then "would cause the rest of the body to be parsed as the start of a new request (request smuggling)", so the decoder resets only when no body byte has arrived ([`userEventTriggered`][n-expect]).

**Response pairing.** `HttpClientCodec` keeps a queue of request methods, because a response to `HEAD` has no body whatever its headers say. Until CVE-2026-42584 it popped the queue once for every response, `1xx` included. A `103` before the first response shifted the pairing, and a `GET` body was parsed as the next status line ([advisory][n-cve-42584]). The fix is one early return for informational statuses ([`HttpClientCodec.java`][n-pairing]).

**The JDK parser** is byte-at-a-time over an enum of 13 states, accumulating into a `StringBuilder` ([`Http1HeaderParser.java`][j-h1parser]).

## HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

### Netty

**Decorated codec.** The core frame reader and connection decoder know the protocol. Each abuse limit is a wrapper around the reader's listener or the writer: consecutive empty DATA frames, received resets, sent resets, outstanding control frames ([`AbstractHttp2ConnectionHandlerBuilder.java`][n-h2-defaults]). A limit can be added without touching the state machine. The weakness is that each wrapper sees one frame type and none sees total work.

**Header blocks.** `HEADERS` and `CONTINUATION` fragments accumulate until `END_HEADERS`. There are two thresholds ([`calculateMaxHeaderListSizeGoAway`][n-goaway-size]). Above the advertised list size the stream fails, but decoding continues so that the [HPACK](./concepts.md#hpack) table stays synchronised. Above 1.25 times that size the connection closes. The decoder's sink stops storing fields once the limit is passed and raises the error only after the whole block is decoded, "to prevent dynamic table corruption" ([`HpackDecoder.java`][n-hpack-defer], [sink][n-hpack-sink]).

**Receive window.** A `WINDOW_UPDATE` goes out when half the window has been consumed ([`DefaultHttp2LocalFlowController.java`][n-ratio]). Auto-tuning is new and off by default. It estimates the round trip without sending a `PING`: it times the gap between a `WINDOW_UPDATE` and the first byte that only that update could have allowed. The window then grows to `2 / ratio` times the bytes consumed per round trip, and is announced by an update that was due anyway ([`WindowAutoTuner`][n-autotune]). The connection window is kept at twice the stream window. The documentation is candid that the peer controls the sample and can inflate it up to one second ([builder][n-autotune-doc]).

**Send scheduling.** The default distributor is a weighted fair queue over the RFC 7540 dependency tree ([`DefaultHttp2RemoteFlowController.java`][n-wfq-default], [`WeightedFairQueueByteDistributor.java`][n-wfq]). A uniform round-robin alternative exists. Both hand out at least 16 KiB per turn. [RFC 9113 section 5.3][rfc9113-5.3] has since deprecated that [priority](./concepts.md#stream-priority) scheme.

### JDK client

- **Large fixed windows.** Each stream gets 16 MiB. The connection window is documented as 2^26 bytes, in the [module documentation][j-props] and in a comment, but the code computes `K*K*32`, which is 2^25 ([`Http2ClientImpl.java`][j-connwin]). The running client confirms the code: its first `WINDOW_UPDATE` was 33,488,897, which is 2^25 − 65,535.
- **The connection reads without demand.** The frame subscriber requests `Long.MAX_VALUE` buffers from the socket ([`Http2Connection.java`][j-h2-unbounded]). [Flow control](./concepts.md#flow-control) is therefore the only bound on buffered data, and a stalled subscriber can hold 16 MiB per stream.
- **Two-counter window accounting.** `received` counts bytes processed and `unprocessed` counts bytes queued. Their sum is compared with the window, so a server that ignores the window is detected ([`WindowUpdateSender.java`][j-winsender]). Earlier versions did not check. JDK 21.0.8 lists it as an enhancement: the client "will now report HTTP/2 flow control errors to the server" ([release notes][j-rn-2108]).
- **Every dropped DATA frame must return credit.** Three functions cover the cases: queued then dropped, dropped before queueing, consumed ([`Http2Connection.java`][j-drop]).
- **Unknown streams.** Headers for a closed stream are still decoded, for HPACK state, up to 1,024 such frames per connection ([same file][j-orphans]).
- **No queueing at the stream limit.** There is one connection per origin. When the server's concurrent-stream limit is reached, the request fails with `IOException("too many concurrent streams")` ([`reserveStream0`][j-toomany]). The retry logic does not classify that as retriable, so the application sees it.

## TLS & ALPN

Netty wraps the JDK's `SSLEngine` or OpenSSL/BoringSSL in `SslHandler`, with a 10-second handshake timeout and a 3-second `close_notify` flush timeout ([`SslHandler.java`][n-ssl-timeouts]). `ApplicationProtocolNegotiationHandler` holds back all messages until the handshake reports a protocol, then lets a callback build the pipeline. With no [ALPN](./concepts.md#alpn) result it uses a configured fallback ([source][n-alpn]).

Reading the server name costs memory before anything is authenticated. A ClientHello carries a 24-bit length, and the handler allocated that much at once: up to 16 MiB per connection. The first fix (CVE-2023-34462) added a limit parameter but left its default at zero, meaning no limit. The common constructors stayed vulnerable until CVE-2026-45416 ([first][n-cve-34462], [second][n-cve-45416]). The default is now 64 KiB ([`SslClientHelloHandler.java`][n-hello-max]).

The JDK client offers `h2` and `http/1.1` on TLS connections and uses the result. If the server picks HTTP/1.1, the same TLS connection is handed to the HTTP/1.1 path through an exception that carries it, and the origin is remembered in a `failures` set so later requests skip the HTTP/2 path ([`Http2ClientImpl.java`][j-h2pool], [`ExchangeImpl.java`][j-downgrade]). No path ever removes an origin from that set.

For plain `http://` the client still attempts the `h2c` upgrade by default. The first request to an origin carries `Upgrade: h2c`, `HTTP2-Settings` and `Connection: Upgrade, HTTP2-Settings` (observed on both JDKs). On `101` the HTTP/1.1 connection becomes HTTP/2 stream 1 ([`Exchange.java`][j-h2c]). [RFC 9113 section 3.1][rfc9113-3.1] deprecates that mechanism. The transition is the most delicate code in the client: leftover bytes, an exchange that changes type while a timeout may fire on another thread, and a preface that must be sent before frames are processed.

## Connection lifecycle (pool, DNS/Happy Eyeballs, timeouts, retries, graceful shutdown)

**Netty** supplies parts. `FixedChannelPool` bounds connections and pending acquisitions, is LIFO or FIFO by constructor flag, and health-checks on release ([`FixedChannelPool.java`][n-pool]). Timeouts are separate handlers (`IdleStateHandler`, `ReadTimeoutHandler`). A search for Happy Eyeballs in the checkout finds nothing. For HTTP/2 [graceful shutdown](./concepts.md#graceful-shutdown), closing the channel sends `GOAWAY`, waits for active streams, and force-closes after 30 seconds ([`Http2ConnectionHandler.java`][n-graceful], [default][n-codecutil]).

**The JDK pool:**

- HTTP/1.1 idle connections are keyed by TLS flag, destination and proxy. For TLS the host name is compared as well as the address ([`ConnectionPool.java`][j-key]).
- Reuse is **FIFO**: return appends, checkout removes the first ([`findConnection`][j-fifo]). The least recently used connection, the one most likely to have been closed by the server, is chosen first.
- The number of idle connections is unbounded by default and the number of active ones cannot be bounded at all. Idle connections live 30 seconds ([properties][j-props]).
- An idle connection keeps a read outstanding through `CleanupTrigger`. End of stream, an error or any byte removes and closes it, the last as "Data received while in pool" ([`CleanupTrigger`][j-cleanup]). For a completion-based client this is the natural form: one pending `recv` per idle connection.
- Concurrent first requests to an origin each open a connection. The first to finish enters the HTTP/2 map and the rest close after their stream ([`Http2ClientImpl.java`][j-h2pool]).
- Idle expiry and checkout race. `tryReserveForPoolCheckout` re-checks the idle deadline under the lock, because the timer may be late ([`Http2Connection.java`][j-checkout]).
- A direct connection resolves the host with `new InetSocketAddress(host, port)`, which holds one address ([`HttpRequestImpl.java`][j-addr]). There is no [Happy Eyeballs](./concepts.md#happy-eyeballs) and no fallback to a second address.

**Retries** are decided in one function with named causes ([`checkRetryEligible`][j-retry]):

| Cause                                                                      | Retry                 | Limit |
| -------------------------------------------------------------------------- | --------------------- | ----- |
| Connect failed                                                             | Any method            | Once  |
| Pooled connection died before the first response byte                      | `GET` and `HEAD` only | 5     |
| Marked unprocessed: above the `GOAWAY` last stream id, or `REFUSED_STREAM` | Any method            | 5     |
| Anything else                                                              | No                    |       |

A connect retry keeps the original connect deadline, so a retry cannot double the timeout ([`ConnectTimeoutTracker`][j-timer]). The [idempotent](./concepts.md#safe-and-idempotent-methods) set is narrower than the RFC's, which also includes `PUT` and `DELETE`. A property widens it to every method at once, `POST` included, with nothing in between. Body [replay](./concepts.md#replay-and-retry) is by contract: a publisher may be subscribed to again and must produce the same data ([`HttpRequest.java`][j-publisher]).

**Timeouts.** There is no default request timeout: leaving it unset means "block forever". The meaning of the setting changed as well. In the examined revision it runs until the body is consumed ([`HttpRequest.java`][j-timeout]). On 25.0.4.1 a request with a 3-second timeout, whose headers had arrived and whose body never ended, was still blocked when the probe was killed after 90 seconds.

## Memory, buffers & backpressure

### Reference counting

`ByteBuf` is manually reference counted, on a garbage-collected runtime, because direct buffers are expensive to allocate and slow to reclaim. The rule is that whoever touches a buffer last releases it ([wiki][doc-refcnt]). It is a convention. Nothing in the type system states it. The safety net is a leak detector that samples one allocation in 128 and reports buffers that were collected without being released ([`ResourceLeakDetector.java`][n-leak]).

The failure modes on record are specific:

- **Evaluation order.** `decompressor.writeInbound(data.retain())` retains first. `writeInbound` then throws because the channel is closed. One direct buffer leaks per DATA frame, which a remote peer can repeat (CVE-2026-56819, [advisory][n-cve-56819]).
- **An owner that throws half-way.** In the same class the flow controller could throw between taking ownership and releasing it (CVE-2026-48043, [advisory][n-cve-48043]).

Both are errors on paths where an exception crosses an ownership transfer. In a move-only design such a path does not compile.

### Allocation

The default allocator is now `AdaptiveByteBufAllocator` ([`ByteBufUtil.java`][n-alloc-default]), replacing the jemalloc-style pooled allocator. It keeps histograms of requested sizes and picks a chunk size that serves about ten allocations of the 99th-percentile size, from 128 KiB up to 8 MiB ([`AdaptivePoolingAllocator.java`][n-adaptive]).

The JDK client pools only the encrypted read buffers of TLS connections: at most three direct buffers for the whole client, 16 KiB each by default, shared because one selector thread does all reads ([`Http2Connection.java`][j-buffers], [`SocketTube.java`][j-readavail]). Everything else is garbage. Plain connections cut slices from a shared buffer until it is full.

### Backpressure

Netty reports it as **writability**, a boolean with high and low water marks per channel. A stream's child channel becomes writable again only when it is below its low mark and the parent is writable too ([`AbstractHttp2StreamChannel.java`][n-writable]). Handlers may ignore it: "the excessive writes will be buffered by the parent channel" ([`Http2MultiplexHandler.java`][n-mux-doc]). So [backpressure](./concepts.md#backpressure) is advisory, and memory is bounded only if every handler cooperates.

The JDK client expresses it as **demand**, a count of items the consumer will accept. An HTTP/2 stream delivers a DATA frame only if demand can be decremented, and returns window credit after `onNext` returns ([`Stream.java`][j-schedule]). Demand counts buffers, not bytes, which is why the client must add its own byte accounting in the window. A consumer that stops requesting without cancelling holds the connection. The API documentation asks implementers to do one or the other ([`HttpResponse.java`][j-subscriber]).

## Limits & hardening

| Limit                                 | Netty default                                                       | JDK client default                                  |
| ------------------------------------- | ------------------------------------------------------------------- | --------------------------------------------------- |
| Start line                            | 4,096 bytes ([source][n-h1-defaults])                               | Counted in the header limit                         |
| Header section, HTTP/1.1              | 8,192 bytes                                                         | 384 KiB, plus 32 bytes per field ([props][j-props]) |
| Header list, HTTP/2                   | 8,192 bytes; connection error at 1.25 times ([source][n-codecutil]) | 384 KiB                                             |
| Chunk header line                     | 4,096 bytes, as a start line                                        | —                                                   |
| Body size                             | None in the decoder; `HttpObjectAggregator` takes a limit           | None                                                |
| Concurrent streams                    | 100, enforced at once                                               | 100 pushed streams, 0 when push is not requested    |
| Received or sent `RST_STREAM`         | 200 per 30 s each, servers only ([source][n-h2-defaults])           | None                                                |
| Consecutive empty DATA frames         | 2                                                                   | None                                                |
| Small `CONTINUATION` frames per block | 16 below 8 KiB ([source][n-small-cont])                             | None; bounded by the header limit                   |
| Outstanding control-frame replies     | 10,000                                                              | None                                                |
| Interim responses per request         | None                                                                | 8                                                   |
| HPACK insertions per block            | None                                                                | 512                                                 |
| Pipelined requests                    | 128, only inside the content encoder ([source][n-pipeline-max])     | Not applicable: the client does not pipeline        |
| ClientHello                           | 64 KiB                                                              | Not applicable                                      |

The JDK's three own limits (header size, interim responses, HPACK insertions) arrived together in the October 2024 security release ([17.0.13 release notes][j-rn-17013]). Before it there was no default limit on any of the three. The [OpenJDK advisory of that date][j-adv] lists one `java.net` issue, CVE-2024-21208. Neither page links the two, so that connection is an inference.

### CVEs that changed Netty's HTTP code

| Identifier                    | Defect                                                                                         | Lesson                                                                        |
| ----------------------------- | ---------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| [CVE-2025-58056][n-cve-58056] | A bare LF ended a chunk extension                                                              | Harmless alone; smuggling next to a proxy with the opposite flaw              |
| [CVE-2026-33870][n-cve-33870] | Line end searched for inside a quoted extension value                                          | Fixing the terminator was not enough; the grammar had to be parsed            |
| [CVE-2026-42580][n-cve-42580] | Chunk size overflowed `int` and wrapped to a valid value; the check was for negative           | Test the bound before the multiplication, not the sign after it               |
| [CVE-2026-42581][n-cve-42581] | `Content-Length` removed next to chunked, but only for HTTP/1.1                                | A sanitising rule scoped by version leaves the other version open             |
| [CVE-2026-42585][n-cve-42585] | `Transfer-Encoding: chunked, identity` treated as chunked                                      | The last coding decides, not any mention of it                                |
| [CVE-2026-50020][n-cve-50020] | Every control character skipped before a request line                                          | The RFC allows an empty line there, nothing more                              |
| [CVE-2026-41417][n-cve-41417] | URI validated in the constructor but not in `setUri`                                           | Validate where bytes are serialized                                           |
| [CVE-2026-59899][n-cve-59899] | Unbounded queue of `Accept-Encoding` values under pipelining                                   | Any per-request side table needs a bound                                      |
| [CVE-2026-42587][n-cve-42587] | Decompression limit honoured for gzip, ignored for Brotli, Zstandard, Snappy                   | A limit belongs in the wrapper around codecs, not in each codec               |
| [CVE-2026-59900][n-cve-59900] | `:authority` and `host` both copied to HTTP/1.1                                                | Translation must yield exactly one `Host`                                     |
| [Rapid reset, 2023][n-rapid]  | Unlimited client resets                                                                        | Added the received-reset window                                               |
| [CVE-2025-55163][n-cve-55163] | MadeYouReset: the client provokes server resets                                                | Count resets sent as well, whoever is at fault                                |
| [CVE-2026-33871][n-cve-33871] | `CONTINUATION` flood with empty fragments                                                      | A byte limit does not bound the number of frames                              |
| [CVE-2026-47244][n-cve-47244] | No concurrent-stream limit advertised or enforced by default                                   | Enforce locally from the first frame, without waiting for the acknowledgement |
| [CVE-2026-50560][n-cve-50560] | A tiny client `SETTINGS_MAX_HEADER_LIST_SIZE` makes every response fail after the work is done | A peer's setting must not turn into a reset for each request                  |

The reset history shows a pattern. The 2023 limit counted frames received. MadeYouReset moved the frame to the other direction, so the next limit counted frames sent. CVE-2026-50560 then reached the same effect with neither side misbehaving on the wire. Each fix named a frame type, while the resource under attack was work started and thrown away.

## Performance techniques

- **Slices, not copies.** HTTP/1.1 body pieces and header fragments that arrive whole are retained slices ([fragment path][n-fragment]). Header lines are copied into one reusable buffer per decoder, initially 128 bytes ([`HeaderParser`][n-headerparser]).
- **One pass per line.** The line scan is `indexOf(LF)` limited to the remaining allowance, so the size limit also bounds the scan.
- **Static exceptions.** Flood errors are preallocated and carry no stack trace, so an attack does not pay for its own diagnostics ([`Http2MaxRstFrameListener.java`][n-rst-in]).
- **Batching at the read-complete boundary.** Child channels that may receive more frames are queued and get `channelReadComplete`, and hence a flush, once per socket read ([`AbstractHttp2StreamChannel.java`][n-readloop]).
- **Copying small buffers around large ones.** For zero-copy sends the transport merges small pieces and passes only large buffers by reference ([`IoUringSocketChannel.java`][n-zc-batch]).

Neither repository publishes HTTP throughput figures next to this code. None are quoted here.

## Lessons for `sparkles:http`

1. **Let the parser return "must close" as data.** Netty rejects what the RFC allows because its codec cannot promise to close. A [sans-I/O](./sans-io.md) core that returns a persistence verdict with each message lets the connection owner carry it out. Strict rejection is still the better default for requests.
2. **Take the framing decision in one function.** It takes all framing fields, follows the order of [RFC 9112 §6.3][rfc9112-6.3] and returns `none`, `length(n)`, `chunked`, `untilClose` or an error.
3. **Parse or refuse chunk extensions; never skip them.** Netty needed two CVEs to learn it. Refusal is smaller than Netty's grammar machine.
4. **Limit counts as well as bytes**: frames per header block, table insertions per block, interim responses, orphaned header frames, pending replies.
5. **Meter discarded work, not frame types.** Charge a stream at `HEADERS` and refund it when it completes with a response. That covers rapid reset, MadeYouReset and the small-header-list variant with one counter.
6. **Enforce the advertised limits immediately**, from the first byte on the connection.
7. **Move-only buffers answer both refcount CVEs.** Event-horizon's verbs already return the buffer with the result. The same rule should hold across every internal hand-off, and slices of a receive buffer need one counted owner rather than a count per slice.
8. **Two header-size thresholds.** Fail the stream at the first and keep decoding to preserve HPACK state. Close the connection at the second.
9. **Keep one `recv` pending on idle connections**, so that a late byte or a close removes the connection before reuse. Prefer LIFO checkout, unlike the JDK.
10. **Queue at the stream limit** with a deadline, or open another connection. Failing the request, as the JDK does, moves the problem to every caller.
11. **Implement no `h2c` upgrade.** Prior knowledge covers cleartext HTTP/2 without a protocol switch in the middle of an exchange.
12. **Estimate the round trip from flow control.** Netty's window tuner sends no extra frames. Cap the result, since the peer controls the sample.
13. **A per-stream fiber replaces the child channel.** Most of Netty's stream-channel code imitates a socket for callback handlers. A blocking-style `read` and `write` on a stream handle needs none of it.

## Strengths

- **Netty:** strict framing by default, with old behaviour behind named switches; parse failures as values; abuse limits that compose; an io_uring transport under unchanged codecs, with explicit ownership of in-flight buffers.
- **JDK client:** retry causes separated by what is known about delivery; `GOAWAY` and `REFUSED_STREAM` retried safely for any method; idle connections watched; dropped DATA frames accounted for in every path.

## Weaknesses

- **Netty:** reference counting is unenforced and still produces remotely triggered leaks; backpressure is advisory; no overall accounting of work; limits scattered over handlers a user must know to install; no client policy layer.
- **JDK client:** no bound on active connections; FIFO reuse; no address fallback; failure at the stream limit; documentation that disagrees with the code about the connection window; `h2c` upgrade attempted by default.

## Key design decisions and trade-offs

| Decision                                                | Rationale                                               | Trade-off                                                             |
| ------------------------------------------------------- | ------------------------------------------------------- | --------------------------------------------------------------------- |
| Netty ships codecs, not a server or client              | One implementation under many products                  | Rules that need request/response pairing cannot be enforced           |
| A child channel per HTTP/2 stream                       | HTTP/1.1 handlers run unchanged on streams              | A large imitation of socket behaviour, with stall and ordering bugs   |
| Abuse limits as decorators                              | Added per attack without touching the state machine     | Each covers one frame type; the next variant passes                   |
| Manual reference counts for buffers                     | Direct memory without waiting for the collector         | Leaks and double releases; a sampling detector instead of a guarantee |
| Parse errors delivered as messages with a failed result | The application can answer 400 before closing           | A handler that does not check the result treats a bad message as good |
| JDK: demand-based body flow                             | A standard contract; no blocking of the selector thread | Demand counts buffers, so byte bounds need a second mechanism         |
| JDK: one selector thread per client                     | Simple ordering and three shared read buffers           | HPACK decoding and all reads share one core                           |
| JDK: 16 MiB stream windows                              | Throughput without tuning on long paths                 | Up to 16 MiB held per stalled stream                                  |
| JDK: retry only `GET` and `HEAD` after a silent close   | No duplicate side effects                               | `PUT` and `DELETE` fail on ordinary keep-alive races                  |

## Sources

- Netty at `715c7f86`: `codec-http`, `codec-http2`, `buffer`, `handler/ssl` and `transport-classes-io_uring`. The Netty [advisories][n-advisories] were read through the GitHub advisory database.
- OpenJDK at `c35f7417`: `src/java.net.http`. The checkout has a single commit, so history was taken from release notes.
- Related surveys here: [Java asynchronous I/O](../async-io/java.md), [Go](./go.md), [.NET](./dotnet.md).

<!-- References -->

[netty-repo]: https://github.com/netty/netty
[jdk-repo]: https://github.com/openjdk/jdk
[doc-netty]: https://netty.io/wiki/user-guide-for-4.x.html
[doc-refcnt]: https://netty.io/wiki/reference-counted-objects.html
[rfc9112-6.1]: https://www.rfc-editor.org/rfc/rfc9112#section-6.1
[rfc9112-6.3]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[rfc9112-7.1.1]: https://www.rfc-editor.org/rfc/rfc9112#section-7.1.1
[rfc9113-3.1]: https://www.rfc-editor.org/rfc/rfc9113#section-3.1
[rfc9113-5.3]: https://www.rfc-editor.org/rfc/rfc9113#section-5.3
[n-decode]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L369-L571
[n-h1-defaults]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L147-L159
[n-clte]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L940-L956
[n-clte-code]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L988-L1000
[n-te-rules]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L856-L869
[n-te-last]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L896-L930
[n-crlf]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L527-L539
[n-invalid]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L738-L777
[n-expect]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L633-L659
[n-headerparser]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpObjectDecoder.java#L1308-L1374
[n-chunkline]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpChunkLineValidatingByteProcessor.java#L22-L178
[n-pairing]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpClientCodec.java#L342-L402
[n-pipeline-max]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http/src/main/java/io/netty/handler/codec/http/HttpContentEncoder.java#L60
[n-stall]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/AbstractHttp2StreamChannel.java#L872-L885
[n-writable]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/AbstractHttp2StreamChannel.java#L255-L290
[n-readloop]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/AbstractHttp2StreamChannel.java#L892-L937
[n-mux-doc]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/Http2MultiplexHandler.java#L85-L93
[n-h2-defaults]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/AbstractHttp2ConnectionHandlerBuilder.java#L78-L120
[n-autotune-doc]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/AbstractHttp2ConnectionHandlerBuilder.java#L535-L557
[n-codecutil]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/Http2CodecUtil.java#L103-L143
[n-goaway-size]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/Http2CodecUtil.java#L136-L139
[n-hpack-defer]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/HpackDecoder.java#L121-L138
[n-hpack-sink]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/HpackDecoder.java#L524-L571
[n-ratio]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/DefaultHttp2LocalFlowController.java#L528-L548
[n-autotune]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/DefaultHttp2LocalFlowController.java#L567-L676
[n-wfq-default]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/DefaultHttp2RemoteFlowController.java#L67-L70
[n-wfq]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/WeightedFairQueueByteDistributor.java#L44-L89
[n-graceful]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/Http2ConnectionHandler.java#L545-L594
[n-small-cont]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/DefaultHttp2FrameReader.java#L731-L736
[n-fragment]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/DefaultHttp2FrameReader.java#L738-L746
[n-rst-in]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/codec-http2/src/main/java/io/netty/handler/codec/http2/Http2MaxRstFrameListener.java#L26-L65
[n-ssl-timeouts]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/handler/src/main/java/io/netty/handler/ssl/SslHandler.java#L559-L560
[n-alpn]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/handler/src/main/java/io/netty/handler/ssl/ApplicationProtocolNegotiationHandler.java#L106-L175
[n-hello-max]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/handler/src/main/java/io/netty/handler/ssl/SslClientHelloHandler.java#L45-L63
[n-pool]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport/src/main/java/io/netty/channel/pool/FixedChannelPool.java#L155-L176
[n-leak]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/common/src/main/java/io/netty/util/ResourceLeakDetector.java#L46-L59
[n-alloc-default]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/buffer/src/main/java/io/netty/buffer/ByteBufUtil.java#L81-L100
[n-adaptive]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/buffer/src/main/java/io/netty/buffer/AdaptivePoolingAllocator.java#L59-L120
[n-uring-recv]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/AbstractIoUringStreamChannel.java#L508-L602
[n-uring-nobufs]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/AbstractIoUringStreamChannel.java#L619-L635
[n-uring-flags]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/IoUring.java#L188-L200
[n-ring-use]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/IoUringBufferRing.java#L221-L271
[n-zc-config]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/IoUringSocketChannelConfig.java#L38-L39
[n-zc-pending]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/PendingZeroCopyWrites.java#L36-L121
[n-zc-batch]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/transport-classes-io_uring/src/main/java/io/netty/channel/uring/IoUringSocketChannel.java#L167-L215
[n-advisories]: https://github.com/netty/netty/security/advisories
[n-cve-34462]: https://github.com/advisories/GHSA-6mjq-h674-j845
[n-cve-45416]: https://github.com/advisories/GHSA-x4gw-5cx5-pgmh
[n-cve-56819]: https://github.com/advisories/GHSA-93wv-jw9v-4972
[n-cve-48043]: https://github.com/advisories/GHSA-c2gf-v879-257j
[n-cve-58056]: https://github.com/advisories/GHSA-fghv-69vj-qj49
[n-cve-33870]: https://github.com/advisories/GHSA-pwqr-wmgm-9rr8
[n-cve-42580]: https://github.com/advisories/GHSA-m4cv-j2px-7723
[n-cve-42581]: https://github.com/advisories/GHSA-xxqh-mfjm-7mv9
[n-cve-42584]: https://github.com/advisories/GHSA-57rv-r2g8-2cj3
[n-cve-42585]: https://github.com/advisories/GHSA-38f8-5428-x5cv
[n-cve-50020]: https://github.com/advisories/GHSA-hvcg-qmg6-jm4c
[n-cve-41417]: https://github.com/advisories/GHSA-v8h7-rr48-vmmv
[n-cve-59899]: https://github.com/advisories/GHSA-q4f6-jm68-57ww
[n-cve-42587]: https://github.com/advisories/GHSA-f6hv-jmp6-3vwv
[n-cve-59900]: https://github.com/advisories/GHSA-c69g-56f8-xwqj
[n-rapid]: https://github.com/advisories/GHSA-xpw8-rcwv-8f8p
[n-cve-55163]: https://github.com/advisories/GHSA-prj3-ccx8-p6x4
[n-cve-33871]: https://github.com/advisories/GHSA-w9fj-cfpg-grvv
[n-cve-47244]: https://github.com/advisories/GHSA-5x3r-wrvg-rp6q
[n-cve-50560]: https://github.com/advisories/GHSA-563q-j3cm-6jxm
[j-props]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/module-info.java#L26-L250
[j-flowtube]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/common/FlowTube.java#L32-L45
[j-ssl]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/common/SSLFlowDelegate.java#L52-L107
[j-seq]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/common/SequentialScheduler.java#L60-L97
[j-h1parser]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http1HeaderParser.java#L52-L141
[j-h2-doc]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L106-L134
[j-buffers]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L167-L208
[j-orphans]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L438-L444
[j-toomany]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L609-L647
[j-drop]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L1104-L1157
[j-checkout]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L1585-L1598
[j-h2-unbounded]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2Connection.java#L1940-L1945
[j-connwin]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2ClientImpl.java#L279-L297
[j-h2pool]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Http2ClientImpl.java#L70-L160
[j-winsender]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/WindowUpdateSender.java#L41-L139
[j-downgrade]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/ExchangeImpl.java#L528-L536
[j-h2c]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Exchange.java#L673-L750
[j-key]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/ConnectionPool.java#L74-L119
[j-fifo]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/ConnectionPool.java#L262-L300
[j-cleanup]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/ConnectionPool.java#L577-L614
[j-addr]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/HttpRequestImpl.java#L449-L469
[j-retry]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/MultiExchange.java#L583-L733
[j-timer]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/MultiExchange.java#L134-L165
[j-publisher]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/java/net/http/HttpRequest.java#L601-L612
[j-timeout]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/java/net/http/HttpRequest.java#L253-L284
[j-subscriber]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/java/net/http/HttpResponse.java#L1030-L1040
[j-readavail]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/SocketTube.java#L1118-L1168
[j-schedule]: https://github.com/openjdk/jdk/blob/c35f74179474524a5fa013f6f425691fea3e0cf6/src/java.net.http/share/classes/jdk/internal/net/http/Stream.java#L195-L285
[j-rn-17013]: https://www.oracle.com/java/technologies/javase/17-0-13-relnotes.html
[j-rn-2108]: https://www.oracle.com/java/technologies/javase/21-0-8-relnotes.html
[j-adv]: https://openjdk.org/groups/vulnerability/advisories/2024-10-15
