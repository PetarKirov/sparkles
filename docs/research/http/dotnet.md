# Kestrel and SocketsHttpHandler (.NET)

The server and the client of the .NET platform: two separately designed HTTP stacks, one built on pipes with explicit thresholds, the other on a connection pool whose published revisions record what each earlier design got wrong.

| Field          | Value                                                                                                         |
| -------------- | ------------------------------------------------------------------------------------------------------------- |
| Language       | C#                                                                                                            |
| License        | MIT                                                                                                           |
| Repository     | [dotnet/aspnetcore][asp-repo] (Kestrel), [dotnet/runtime][rt-repo] (`System.Net.Http`, `System.IO.Pipelines`) |
| Documentation  | [Kestrel][doc-kestrel], [`SocketsHttpHandler`][doc-shh]                                                       |
| Category       | Managed-runtime server and client                                                                             |
| Checkouts read | `dotnet/aspnetcore` `f7aa657f` (2026-12-30), `dotnet/runtime` `9835d335` (2026-12-30), both 12.0 development  |
| Protocols      | HTTP/1.1, HTTP/2 and HTTP/3 in both; HTTP/3 through MsQuic, see [HTTP/3](./http3.md)                          |

## Overview

### What it solves

Kestrel is the server under every ASP.NET Core application. It must face the Internet directly, so it ships limits for size, count, time and data rate. `SocketsHttpHandler` is the client under `HttpClient`. It must serve both a desktop application that makes ten requests and a gateway that makes hundreds of thousands per second.

The two share almost no code. The HPACK decoder and the HTTP/2 constants are common source files, compiled into both.

### Design philosophy

Kestrel copies its limits from servers that operators already know, and each constant says where it came from ([`KestrelServerLimits.cs`][k-limits]): the request-line limit "Matches the default large_client_header_buffers in nginx", the field count "Matches the default LimitRequestFields in Apache httpd", the body size matches IIS.

`SocketsHttpHandler` puts the memory decision on the caller. The comment on its connection window is the clearest example:

> We don't really care about limiting control flow at the connection level. We limit it per stream, and the user controls how many streams are created. So set the connection window size to a large value.
>
> — [`Http2Connection.cs`][c-window]

## How it works

**Kestrel.** A transport accepts a socket and runs two loops for it: one receives into an input `Pipe`, one sends from an output `Pipe`. An HTTP/1.1 connection reads the input pipe, parses, runs the application, and writes to the output pipe. An HTTP/2 connection reads frames from the pipe on one task, starts each stream on the thread pool, and gives every stream its own output pipe. A single writer task moves data from those pipes to the connection.

**SocketsHttpHandler.** A pool manager maps an authority and proxy to an `HttpConnectionPool`. A request pops an idle connection or joins a queue; the queue decides whether to _inject_ a new connection. An `HttpConnection` serves one request at a time on the caller's own async flow, with no background task. An `Http2Connection` has a reader loop and a writer loop.

## 1. Architecture & I/O boundary

`System.IO.Pipelines` is the boundary in Kestrel. The transport owns the socket and the scheduler; the protocol sees `PipeReader` and `PipeWriter`. Tests and other transports (named pipes, in-memory) supply a pipe pair. This is not [sans-I/O](./concepts.md#sans-io), because protocol code awaits the pipe, but the parser underneath is: [`HttpParser`][k-parser] takes a `SequenceReader<byte>` and a handler, never awaits, and reports complete, incomplete or error.

The parser is generic over a handler constrained to be a struct, so the calls to `OnStartLine` and `OnHeader` are specialised and inlined. This is compile-time design by introspection in C# terms.

A pipe read returns a `ReadOnlySequence<byte>`, a list of segments, and the consumer answers with **two** positions: _consumed_ (free up to here) and _examined_ (do not wake me until there is more than this). The second one is what makes incremental parsing cheap, because a parser that needs a full line is not woken again until new bytes arrive.

Which thread runs a continuation is a property of the pipe ([`IOQueue`][k-ioqueue]). By default application code runs on the thread pool, so a blocked handler cannot stop socket I/O. The option that removes the hop has a name that carries the warning: `UnsafePreferInlineScheduling`.

## 2. HTTP/1.1 parsing & framing

**Parsing.** The request line and headers are found with vectorised searches: [`IndexOfAny(CR, LF)`][k-tryheaders] for a line, and [`IndexOfAny(colon, space, tab)`][k-singleheader] for the name. Token validation uses `SearchValues`, a precomputed vector set. The common methods are recognised by [loading eight bytes and comparing under a mask][k-method]; GET takes a single four-byte comparison.

A header split across two segments takes a slow path that [copies it][k-multispan] to a 256-byte stack buffer or a rented array. Most headers never take it.

**Errors are now values.** The public parser threw exceptions. The current one is a wrapper over [`Try` methods returning `HttpParseResult`][k-parseresult], a struct with a status, a reason, an offset and a length. A peer that sends garbage no longer costs an exception, and the offset is used to log the offending bytes.

**Leniency.** A bare LF [ends a line][k-lf] unless an application switch forbids it. Every occurrence is counted for telemetry, which is how one finds out whether a strict default would break anyone.

**[Framing](./concepts.md#message-framing)** is decided in [`Http1MessageBody.For`][k-bodyfor]:

- Transfer-Encoding whose final coding is not `chunked` is a 400.
- Transfer-Encoding with Content-Length: chunked wins, the length moves to an `X-Content-Length` field so the application can see it, and the connection closes afterwards.
- An HTTP/1.0 POST or PUT without a length is a 411.

**Chunk extensions** have a history. The old parser searched only for CR and skipped everything before it, so a bare LF inside an extension was invisible to Kestrel and a line end to the proxy in front. That was CVE-2025-55315, scored [9.9][adv-55315], and the [fix][pr-64037] rejects an unpaired CR or LF. In 2026 a [second change][pr-68465] replaced the search with [a state machine for the full grammar][k-chunkext], quoted strings included, and the development branch goes further: a request with any chunk extension is [refused unless a switch enables them][k-extreject].

**The chunk-size prefix** is limited to eight hexadecimal digits, and a size above `7FFFFFFF` is [an error][k-chunkprefix].

## 3. HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

**Server output.** One bounded channel carries output producers, not bytes. A stream with something to send schedules itself; [the writer loop][k-writeloop] takes one producer, sends what the stream and connection windows allow, and lets the stream reschedule itself at the back. The result is [round robin](./concepts.md#stream-priority) over ready streams. Kestrel implements neither RFC 7540 nor RFC 9218 priorities. The channel holds as many entries as there can be tracked streams, and when it is full [the connection is closed][k-schedule]: a client that resets faster than the writer drains reaches that state.

Producers blocked on the connection window wait in a second queue, which is also bounded, at [four times the tracked streams][k-fcqueue]. The stream that used the last of the window goes to the back, which prevents one download from taking every WINDOW_UPDATE.

**Server input.** The stream's request pipe has a pause threshold of [one byte more than the advertised window][k-streampipe], so the pipe never blocks the frame loop: [flow control](./concepts.md#flow-control) is the only backpressure. Credit returns in batches when [more than half the window][k-inputflow] is pending.

**Client window: measured, not configured.** The 64 KiB default stalled long links; the .NET 6 post gives [2.5 Mbit/s against 10 Mbit/s for curl][net6] on one Atlantic link. The client now [grows each stream's window][c-windowmgr] from observations:

1. It estimates the minimum round-trip time with PING frames: an initial burst of 4, then at most one every 2 seconds, and only while DATA or HEADERS arrive.
2. Credit is returned when one eighth of the window has been consumed.
3. At that moment, if `delivered × rtt > window × elapsed`, the consumer drained the window faster than the link refilled it, and the window doubles, up to 16 MiB.

The comments beside it list three server behaviours that punish PINGs, including Google servers that reset their PING counter only when they _receive_ DATA, HEADERS or WINDOW_UPDATE. The client therefore sends a WINDOW_UPDATE before each measuring PING.

The connection window is fixed at [64 MiB][c-window].

**HPACK.** The [decoder][c-hpack] is a resumable state machine: it can stop inside an integer or a string and continue with the next segment, so a header block needs no reassembly. Strings are bounded by the header limit before they are decoded. The server handler receives [the static-table index][k-onheader] along with the bytes, so a well-known field goes straight to its slot without comparing names.

**A malformed field is a connection error, not a stream error.** The code says why: a stream error "interrupts the header decompression state and may corrupt subsequent header frames on other streams" ([source][k-onheader]). To reject one stream, a decoder must still process the rest of the block.

**Settings.** A change of the initial window [walks every stream][k-settingswalk]; compare [Go's relative windows](./go.md). The peer's frame size is capped at the server's own, because the server sizes response buffers from it.

## 4. TLS & ALPN

Both sides wrap the transport stream in `SslStream`. The server negotiates [ALPN](./concepts.md#alpn) `h2` and `http/1.1` and allows [10 seconds][k-handshake] for the handshake. If a plaintext HTTP port receives a byte that looks like a TLS record, the parser [reports exactly that][k-tls16] instead of an invalid request line. Kestrel likewise detects an HTTP/1 request on an HTTP/2-only port and answers with an HTTP/1 400.

In the client pool ALPN decides the pool's shape. The first `https` connection is attempted as HTTP/2. If the server chooses HTTP/1.1, the pool [clears its HTTP/2 flag, moves the connection to the HTTP/1.1 side and tells every queued HTTP/2 waiter to downgrade][c-downgrade], unless that would exceed the HTTP/1.1 limit, in which case the connection is thrown away.

## 5. Connection lifecycle (pool, DNS, timeouts, retries, shutdown)

**[Pool](./concepts.md#connection-pool) revisions.** The [networking posts][net7] document three designs:

| Version | Behaviour                                                                         | Problem found                                                             |
| ------- | --------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| .NET 5  | A request that finds no connection starts one and waits for that one              | It keeps waiting when another connection becomes free                     |
| .NET 6  | Requests queue; whichever connection is ready first serves the head               | A failed connect failed the request at the head, which had not started it |
| .NET 7  | A failure reaches only the initiating request; disowned attempts time out quietly | Still the rule in the checkout read here                                  |

The current rules for HTTP/1.1 are [three conditions][c-inject]: more requests queued than connections pending, the limit not reached, and at least one queued request that has not caused an attempt. HTTP/2 allows [one pending connection at a time][c-inject2], and a second connection only if `EnableMultipleHttp2Connections` is set.

A request that is served elsewhere, or cancelled, does not abort its connect attempt. The attempt gets [5 more seconds][c-pending] and then joins the pool or is dropped.

**The lock.** Until .NET 8 one lock guarded the list and the queue. .NET 9 made the idle list a concurrent stack, with a flag that says whether the queue is empty, so [a rent and a return without waiters take no lock][c-return]. The published benchmark went from [666,886 to 892,749 requests per second][net9]. A stack also keeps old connections at the bottom, where they expire.

**Checking an idle connection.** On rent, the client [issues the asynchronous read for the response before it writes the request][c-prepare]. If that read has already completed, the server closed the connection or sent unsolicited bytes, and the connection is discarded. If not, the pending read _is_ the response read, so the check costs no extra system call. The scavenger runs at [a quarter of the idle timeout][c-scavenge], so every 15 seconds by default, and does the same with a [zero-byte read][c-zerobyte], which parks no buffer.

**DNS.** A pooled connection never re-resolves. `PooledConnectionLifetime` limits a connection's age and is infinite by default. The development branch adds [an eviction callback][c-evict], so an application can compare the connected address with a fresh lookup and retire only stale connections. Connecting tries the addresses in sequence: the [request for Happy Eyeballs][rt-26177] has been open since 2018. The socket layer now offers `ConnectAlgorithm.Parallel`, and the handler's [default connect][c-connect] does not use it.

**Timeouts.** Kestrel runs one timer for everything. A [1-second heartbeat][k-heartbeat] ticks each connection, and [`TimeoutControl`][k-timeout] keeps one deadline per connection plus the two rates. Setting a timeout is one store, and precision is a second. If a tick arrives late, the extra time is not charged to clients: the comment assumes "server resource starvation".

**[Retries](./concepts.md#replay-and-retry).** The rules have been narrowed repeatedly. .NET 5 also retried I/O timeouts; .NET 6 [limited retries][net6] to a graceful close. The code now allows [3][c-retries]:

- **HTTP/1.1**: only when the response side reached end of stream before any byte, and [no body was sent][c-canretry]. A TCP reset does not qualify.
- **HTTP/2**: `REFUSED_STREAM`, or a GOAWAY that excludes the stream, and [no response header seen][c-h2reset].

The HTTP/1.1 rule does not consult the method. A POST without content is retried after a clean close, although the server may have acted on it. Go requires [an idempotent method](./concepts.md#safe-and-idempotent-methods) or an `Idempotency-Key` there. In exchange, a GET with a body is retried by Go when the body can be replayed, and never by .NET.

**100-continue.** After a final status of 300 or more, the client [skips a body that is larger than 1024 bytes or of unknown size, and closes; it sends a smaller one][c-100] to keep the connection. The race with the 1-second timer is resolved by one atomic completion that both sides try to set.

**[Shutdown](./concepts.md#graceful-shutdown).** Kestrel asks each connection to close and awaits their tasks together with the host's token; when the token fires it [aborts the rest][k-shutdown]. On HTTP/2 it sends a GOAWAY with the maximum stream id, serves what arrives, and sends [a second one with the last accepted id][k-goaway] when no stream is left.

## 6. Memory, buffers & backpressure

A pipe is a linked list of pooled blocks with two thresholds. A writer that passes the _pause_ threshold gets an incomplete flush task; it resumes when the reader has consumed down to the _resume_ threshold. The gap prevents one wake-up for each byte. The library default is [64 KiB and half of it][rt-pipe]; Kestrel sets [1 MiB for input and 64 KiB for output][k-sockopts], also with half to resume.

This makes [backpressure](./concepts.md#backpressure) compose. A slow application leaves input unread, the input pipe reaches 1 MiB, the receive loop stops, the TCP window closes. A slow client fills the 64 KiB output pipe, and `await response.WriteAsync` does not return.

Blocks are [4096 bytes, pinned, one pool per I/O queue][k-pool]. The pool used to keep every block it had ever allocated. It now evicts every 10 seconds, faster when idle (5% of the blocks) than when returns match rents (1%).

An idle connection [waits for readability before it takes a block][k-waitdata]. `WaitForDataBeforeAllocatingBuffer` is true by default, at the cost of one extra operation per read. The client's HTTP/2 reader does the same with a [zero-byte read][c-h2zero]. Go and `fasthttp` reached the same design in 2026.

**Reuse.** Kestrel keeps the request object between requests on a connection, and pools up to [100 HTTP/2 streams][k-streampool] per connection, expiring after 5 seconds. Only a stream that ended cleanly is reused. When a header has the same bytes as in the previous request, [the old string is returned][k-reuse], so a keep-alive client sending the same user agent allocates nothing for it.

## 7. Limits & hardening

| Kestrel limit                           | Default                            | `SocketsHttpHandler` limit                | Default                             |
| --------------------------------------- | ---------------------------------- | ----------------------------------------- | ----------------------------------- |
| Request line                            | [8 KiB][k-limits]                  | Response header block                     | [64 KiB][c-defaults]                |
| All request headers                     | [32 KiB][k-limits]                 | Response drain                            | [1 MiB, 2 s][c-defaults]            |
| Header fields                           | [100][k-limits]                    | Redirects                                 | [50][c-defaults]                    |
| Request body                            | [30,000,000 bytes][k-limits]       | Connections per server                    | [unlimited][c-maxconn]              |
| Input / output buffered                 | [1 MiB / 64 KiB][k-limits]         | Idle connection                           | [1 minute][c-defaults]              |
| Keep-alive timeout                      | [130 s][k-limits]                  | Connection lifetime                       | [infinite][c-defaults]              |
| Request headers timeout                 | [30 s][k-limits]                   | Connect timeout                           | [infinite][c-defaults]              |
| Minimum rate, request body and response | [240 bytes/s after 5 s][k-minrate] | Expect-continue wait                      | [1 s][c-defaults]                   |
| Concurrent connections                  | [unlimited][k-limits]              | HTTP/2 streams before SETTINGS            | [100][c-defaults2]                  |
| HTTP/2 streams                          | [100][k-h2limits]                  | HTTP/2 stream window                      | [65,535, up to 16 MiB][c-defaults2] |
| HTTP/2 windows, connection and stream   | [1 MiB / 768 KiB][k-h2limits]      | HTTP/2 connection window                  | [64 MiB][c-window]                  |
| HTTP/2 keep-alive PING                  | [off][k-h2limits]                  | HTTP/2 keep-alive PING                    | [off][c-defaults2]                  |
| Body drain after the handler            | [5 s][k-drain]                     | Queued SETTINGS and PING acknowledgements | [1000][c-queued]                    |

`HttpClient.Timeout` sits above the handler and bounds the whole exchange.

**The minimum data rate** is the distinctive defence. Time limits cannot separate a slow attacker from a large upload; a rate can.

- _Reading_: bytes received divided by the time Kestrel spent **waiting**, so slow application code is not charged to the client.
- _Writing_: each write gets the larger of 5 seconds and its size divided by the rate, and [the allowances add up][k-writerate], so a client that was fast earlier is not punished for a small final chunk.
- The read check is skipped while the [connection window is below half][k-timeout], because the server is then the side holding things up.
- Time spent waiting for a WINDOW_UPDATE [counts as writing][k-waitwindow], which closes the attack in which a client opens a window of zero and stays.

The rate was computed per connection. One active upload could hide any number of stalled ones on the same HTTP/2 connection. That became CVE-2026-133296 in December 2026, and the branch now has [a per-stream limiter][k-streamrate]. Under multiplexing, every per-connection limit must be examined again for each stream.

**Rapid reset.** Streams stay in a dictionary until the application has finished with them, whatever the client did. When more than [twice the advertised limit][k-maxtracked] are tracked, new ones are refused with `ENHANCE_YOUR_CALM`; more than 100 refusals within a 5-second window [close the connection][k-calm] (20 per second times 5). The value 20 is commented as "determined empirically using a toy attack client".

**Advisories that changed this code** (from the [GitHub advisory database][ghsa]):

| Advisory                      | Problem                                                                            |
| ----------------------------- | ---------------------------------------------------------------------------------- |
| [CVE-2023-44487][adv-44487]   | Rapid reset; the tracked-stream limit and refusal counter above                    |
| [CVE-2024-30046][adv-30046]   | Deadlock in Kestrel                                                                |
| [CVE-2025-55315][adv-55315]   | Chunk-extension line endings; [request smuggling](./concepts.md#request-smuggling) |
| [CVE-2026-50651][adv-50651]   | HTTP/2 client driven out of memory by a server                                     |
| [CVE-2026-88092][adv-88092]   | After an abort, unread body bytes were parsed as the next request                  |
| [CVE-2026-70188][adv-70188]   | Newlines accepted in HTTP/2 trailers and in values from the dynamic table          |
| [CVE-2026-66822][adv-66822]   | `Proxy-Authorization` kept across a redirect                                       |
| [CVE-2026-133296][adv-133296] | Minimum data rate evaded by slow streams                                           |

CVE-2026-70188 is the instructive one. Values taken from the dynamic table skipped validation because they were assumed to have been checked when inserted, and trailers skipped it altogether. A validity check belongs at the point where a field is delivered, or in the type of the table entry.

## 8. Performance techniques

- **Known headers as a bitmap.** A generator emits a struct with one member per known field and [one 64-bit presence mask][k-headersgen]. Matching switches on the length and compares [2, 4 or 8 bytes at once after clearing the case bit][k-append]. Reset clears the mask; enumeration and [output][k-copyto] follow its set bits.
- **Preformatted output.** Response field names are slices of one constant array that includes the leading CRLF and the colon. The `Date` line is [rebuilt once a second][k-date] by the heartbeat and copied as bytes.
- **Chunk prefix in place.** The writer reserves space for the hexadecimal size [in front of the memory it hands to the application][k-chunkwriter] and fills it in afterwards, so chunked output is not copied.
- **Lazy header values in the client.** Received fields are stored raw and parsed on typed access; the .NET 6 post introduced a view that never validates.
- **Batching on the HTTP/2 writer.** The client writer [drains its queue into one buffer][c-writer] and flushes when the queue is empty or 32 KiB is pending. Latency is unaffected on an idle connection, and coalescing appears by itself under load.
- **HPACK Huffman decoding by table** cut the time to about [0.35 of the original][net6] in their microbenchmark.

## 9. Lessons for `sparkles:http`

1. **Return `(consumed, examined)` from every parser step.** The second number is what a completion loop needs to decide whether to parse again or to receive again. A sans-I/O core should expose it.
2. **Arm the response read before writing the request.** On `io_uring` a receive submitted at rent time is both the liveness check and the first read. Dropping a connection means cancelling one operation. The owned-buffer verb fits, if the buffer is taken from a group only when data arrives.
3. **Copy the injection rule.** Three counters (queued, pending, not yet attempted) and a limit; a failure goes to the initiator only; disowned attempts get a short grace period. Each clause is a fixed bug.
4. **Use a rate as well as deadlines on the server**, measure only time spent waiting for the peer, and measure per stream from the beginning.
5. **One coarse timer per loop.** A tick per second over a list of connections is cheaper than arming a kernel timer per read. It also gives `TestClock` one point of control. Do not charge late ticks to peers.
6. **Grow HTTP/2 stream windows from measured round trips**, under a fixed per-connection memory budget that .NET does not have. The one-line condition is easy to test in `SimNet` with a simulated delay.
7. **Bound every queue, and decide what overflow means.** The writer channel, the window-waiters and the acknowledgement queue all close the connection when full.
8. **Generate the known-header table at compile time.** D can produce the length switch, the masks and the bitmap with CTFE from one list, with no generated file in the tree.
9. **Reject chunk extensions, or parse their whole grammar.** Skipping to the end of the line is the bug.
10. **Validate at delivery, and keep decoding after a bad field** so the HPACK state stays synchronised.
11. **State the retry rule for POST explicitly.** The two large client stacks disagree; "end of stream before the first response byte" does not prove that nothing was processed.

## Strengths

- Every limit has a finite, documented default on the server.
- Backpressure is a property of the pipe, not of each protocol.
- Parsing errors are values, with positions.
- The pool's design history, with benchmark figures, is public.
- Automatic window sizing removes a setting almost nobody tuned.

## Weaknesses

- The client connects with no timeout, never retires a connection by age, and has no overall connection limit.
- No Happy Eyeballs by default.
- The HTTP/2 client accepts 64 MiB per connection from a server.
- No priority support in the server.
- Pipes add a copy for HTTP/2 frames and for chunked bodies, and one scheduling hop.
- Kestrel still accepts a bare LF by default.

## Key design decisions and trade-offs

| Decision                                         | Rationale                                             | Trade-off                                                       |
| ------------------------------------------------ | ----------------------------------------------------- | --------------------------------------------------------------- |
| Pipes between socket and protocol                | One backpressure mechanism; replaceable transports    | Extra scheduling; segments complicate parsers                   |
| Application code on the thread pool              | A blocking handler cannot stop I/O                    | A hop per request, unless `UnsafePreferInlineScheduling` is set |
| One-second heartbeat for all timeouts            | No timer per operation                                | Deadlines are late by up to a second or more                    |
| Minimum data rate                                | Tells slow attackers from large transfers             | Needs exceptions for flow control, and per-stream state         |
| Queue plus injection instead of dial-per-request | A free connection serves the next request at once     | More subtle state; two releases to get right                    |
| Lock-free idle stack                             | One third more throughput on many cores               | A race between return and enqueue that needs a second check     |
| Read-ahead on rent                               | Detects a dead connection without a system call       | A buffer is committed as soon as the connection is rented       |
| RTT-driven window                                | Full speed on long links without large static buffers | Extra PINGs, which some servers punish                          |
| Generated header struct                          | No hashing, no allocation for known fields            | A generated source file of 17,631 lines                         |

## Sources

- `dotnet/aspnetcore` at `f7aa657f`: `src/Servers/Kestrel/Core/src`, `src/Servers/Kestrel/Transport.Sockets/src`, `src/Shared/Buffers.MemoryPool`.
- `dotnet/runtime` at `9835d335`: `System.Net.Http`, `System.IO.Pipelines`, and the shared HPACK sources.
- Networking posts for [.NET 6][net6], [.NET 7][net7] and [.NET 9][net9].
- The [GitHub advisory database][ghsa]; pull requests [#64037][pr-64037] and [#68465][pr-68465].
- Related pages: [.NET async I/O](../async-io/dotnet.md), [Go](./go.md), [security](./security.md).

<!-- References -->

[asp-repo]: https://github.com/dotnet/aspnetcore
[rt-repo]: https://github.com/dotnet/runtime
[doc-kestrel]: https://learn.microsoft.com/en-us/aspnet/core/fundamentals/servers/kestrel
[doc-shh]: https://learn.microsoft.com/en-us/dotnet/api/system.net.http.socketshttphandler
[k-limits]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/KestrelServerLimits.cs#L14-L43
[k-minrate]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/KestrelServerLimits.cs#L355-L394
[k-h2limits]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Http2Limits.cs#L15-L22
[c-window]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Connection.cs#L99-L102
[k-parser]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs
[k-ioqueue]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Transport.Sockets/src/Internal/IOQueue.cs#L11-L65
[k-tryheaders]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L586-L722
[k-singleheader]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L261-L352
[k-method]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/HttpUtilities.cs#L214-L245
[k-multispan]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L215-L259
[k-parseresult]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L403-L544
[k-lf]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L38-L53
[k-bodyfor]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1MessageBody.cs#L126-L232
[adv-55315]: https://github.com/advisories/GHSA-5rrx-jjjq-q2r5
[pr-64037]: https://github.com/dotnet/aspnetcore/pull/64037
[pr-68465]: https://github.com/dotnet/aspnetcore/pull/68465
[k-chunkext]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/ChunkedExtensionParser.cs
[k-extreject]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1ChunkedEncodingMessageBody.cs#L343-L364
[k-chunkprefix]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1ChunkedEncodingMessageBody.cs#L316-L403
[k-writeloop]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2FrameWriter.cs#L176-L350
[k-schedule]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2FrameWriter.cs#L164-L174
[k-fcqueue]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2FrameWriter.cs#L136-L144
[k-streampipe]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Stream.cs#L661-L673
[k-inputflow]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/FlowControl/InputFlowControl.cs#L70-L110
[net6]: https://devblogs.microsoft.com/dotnet/dotnet-6-networking-improvements/
[net7]: https://devblogs.microsoft.com/dotnet/dotnet-7-networking-improvements/
[net9]: https://devblogs.microsoft.com/dotnet/dotnet-9-networking-improvements/
[c-windowmgr]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2StreamWindowManager.cs#L13-L279
[c-hpack]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/Common/src/System/Net/Http/aspnetcore/Http2/Hpack/HPackDecoder.cs#L88-L180
[k-onheader]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L1634-L1720
[k-settingswalk]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L1063-L1086
[k-handshake]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/HttpsConnectionAdapterOptions.cs#L18
[k-tls16]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L354-L362
[c-downgrade]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http2.cs#L309-L381
[c-inject]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http1.cs#L219-L248
[c-inject2]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http2.cs#L146-L178
[c-pending]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/GlobalHttpSettings.cs#L65-L67
[c-return]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http1.cs#L367-L411
[c-prepare]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpConnection.cs#L123-L190
[c-scavenge]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpConnectionPoolManager.cs#L80-L107
[c-zerobyte]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpConnection.cs#L221-L277
[c-evict]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/SocketsHttpHandler.cs#L465-L488
[rt-26177]: https://github.com/dotnet/runtime/issues/26177
[c-connect]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.cs#L699-L715
[k-heartbeat]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/Heartbeat.cs#L8-L11
[k-timeout]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/TimeoutControl.cs#L53-L170
[k-writerate]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/TimeoutControl.cs#L299-L325
[c-retries]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.cs#L27-L28
[c-canretry]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpConnection.cs#L653-L664
[c-h2reset]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Stream.cs#L941-L1010
[c-100]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpConnection.cs#L726-L755
[k-shutdown]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/TransportConnectionManager.cs#L55-L95
[k-goaway]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L1557-L1599
[rt-pipe]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.IO.Pipelines/src/System/IO/Pipelines/PipeOptions.cs#L43-L72
[k-sockopts]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Transport.Sockets/src/SocketConnectionContextFactory.cs#L33-L66
[k-pool]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Shared/Buffers.MemoryPool/PinnedBlockMemoryPool.cs#L16-L222
[k-waitdata]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Transport.Sockets/src/Internal/SocketConnection.cs#L140-L160
[c-h2zero]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Connection.cs#L420-L450
[k-streampool]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L65-L67
[k-reuse]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpRequestHeaders.cs#L18-L75
[c-defaults]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/Common/src/System/Net/Http/HttpHandlerDefaults.cs#L15-L31
[c-defaults2]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/HttpHandlerDefaults.cs#L11-L33
[c-maxconn]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/GlobalHttpSettings.cs#L108-L125
[k-drain]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/Constants.cs#L32
[c-queued]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Connection.cs#L78-L80
[k-waitwindow]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2FrameWriter.cs#L326-L342
[k-streamrate]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/StreamRequestBodyDataRateLimiter.cs
[k-maxtracked]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L224-L227
[k-calm]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http2/Http2Connection.cs#L1369-L1392
[ghsa]: https://github.com/advisories
[adv-44487]: https://github.com/dotnet/aspnetcore/issues/51264
[adv-30046]: https://github.com/advisories/GHSA-hhc7-x9w4-cw47
[adv-50651]: https://github.com/advisories/GHSA-wp74-jgxh-gv4q
[adv-88092]: https://github.com/advisories/GHSA-rv87-ccxw-8ggf
[adv-70188]: https://github.com/advisories/GHSA-fpq8-4vhr-rcxx
[adv-66822]: https://github.com/advisories/GHSA-wxxw-5cvc-53j7
[adv-133296]: https://github.com/advisories/GHSA-c5hg-8685-jpp7
[k-headersgen]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpHeaders.Generated.cs#L380-L430
[k-append]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpHeaders.Generated.cs#L7514-L7560
[k-copyto]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpHeaders.Generated.cs#L14809-L14880
[k-date]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/DateHeaderValueManager.cs#L34-L53
[k-chunkwriter]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/ChunkWriter.cs#L45-L120
[c-writer]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Connection.cs#L1227-L1306
