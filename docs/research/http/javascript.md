# JavaScript runtimes: Node.js, undici, uWebSockets, Bun (C / C++ / JS / Rust)

Four codebases that share one lineage of HTTP/1.1 parsing: a generated state machine with a CVE behind most of its strictness, a client whose defaults encode what goes wrong with reused sockets, and a server that shows how much throughput a small parser and one write per wakeup buy.

| Field                | Value                                                                                                                                           |
| -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| Languages            | TypeScript generating C (llhttp), JavaScript and C++ (Node.js), JavaScript and WebAssembly (undici), C++ (uWebSockets), Rust and C++ (Bun)      |
| Repositories         | [nodejs/llhttp], [nodejs/node], [nodejs/undici], [uNetworking/uWebSockets], [oven-sh/bun]                                                       |
| Reviewed revisions   | llhttp `a3fe8677` (9.5.0), node `df3db6bc` (28.0.0-dev), undici `24e27aee` (8.14.1), uWebSockets `830999c9`, bun `eb0b80c9`; all December 2026  |
| Category             | Parser library (llhttp), client (undici), server (node, uWebSockets), both (Bun)                                                                |
| HTTP/1.1 parser      | llhttp: generated state machine with callbacks; uWebSockets: hand-written, restarts from the beginning; Bun: a Rust crate that performs no I/O  |
| HTTP/2               | node: nghttp2; undici: through `node:http2`; uWebSockets: none                                                                                  |
| I/O model            | Readiness loop, one per thread, callbacks                                                                                                       |
| Related in this tree | [sans-I/O](./sans-io.md), [HTTP/1.1 parsing](./http1-parsing.md), [nghttp2](./nghttp2.md), [security](./security.md), [concepts](./concepts.md) |

---

## Overview

### What it solves

The four are worth reading together because each one answers a question the others leave open.

- **llhttp** parses HTTP/1.x incrementally, in fixed memory, for a host that delivers arbitrary slices. It keeps 96 bytes per connection ([measured](#llhttp-a-generated-state-machine)) and never buffers.
- **undici** is Node's client. `fetch()` is built on it. It is the best-documented record of what breaks when a pooled connection is reused.
- **Node's `http` server** is the record of what happens when limits are added after release: most of its timeouts and counters arrived with a CVE.
- **uWebSockets** is the throughput extreme. **Bun** adopted it, then replaced its HTTP parser with one that has no I/O in it.

### Design philosophy

llhttp exists because its predecessor could not be changed safely. The README opens with the reason:

> Let's face it, http_parser is practically unmaintainable. Even introduction of a single new method results in a significant code churn. — [`README.md`][ll-why]

`http_parser` was hand-unrolled for speed, so every change risked its performance. llhttp describes the grammar and generates the unrolling: "Instead of describing 'how' it should parse the HTTP requests/responses, a maintainer should implement new features in http_parser cautiously, considering possible performance degradation and manually optimizing the new code" ([README][ll-maint]) is what it set out to end. The README claims 156% more bandwidth than `http_parser` on its own benchmark ([table][ll-perf]); the page gives no hardware, so treat the ratio as a claim.

---

## How it works

### llhttp: a generated state machine

The grammar is a TypeScript program of about 1,400 lines. Each node names the bytes it matches and where each match leads ([field name node][ll-field]):

```ts
n('header_field_general')
  .match(this.TOKEN, n('header_field_general'))
  .otherwise(n('header_field_general_otherwise'));
```

`llparse` compiles the graph to C, about 10,500 lines in the copy Node bundles, using 256-entry lookup tables for branches and SSE4.2, NEON or WebAssembly SIMD for runs of one class ([SSE4.2 block][ll-sse]). It checks the graph before generating: it "automatically checks the graph for the absence of loops and correct reporting of the input ranges (spans)" ([README][ll-verify]).

Three properties follow from the generator:

1. **State is data.** The parser is a struct of small integers plus the current state and the current span pointer ([properties][ll-props]). `sizeof(llhttp_t)` is 96 bytes on x86-64 (compiled from the bundled copy). Any split of the input gives the same callbacks.
2. **Partial input yields partial spans.** A header value cut by a read arrives as two `on_header_value` calls. Joining them is the caller's problem, and every embedder has to solve it: Node keeps up to 32 field and value pairs before flushing them to JavaScript ([`kMaxHeaderFieldsCount`][node-32]); undici calls `Buffer.concat` ([`onHeaderValue`][un-onvalue]).
3. **Callbacks steer.** Returning `HPE_PAUSED` stops the parser at that byte; `on_headers_complete` returning 1 means "no body", 2 means "no body, and stop, this is an upgrade" ([contract][ll-cb]). A response to HEAD cannot be framed without that answer, because the response alone does not say which method it answers.

### undici: queue, client, pool, agent

```text
Agent        one entry per origin                         Map<origin, Pool>
 └─ Pool     n clients per origin, FixedQueue of waiting requests
     └─ Client   one connection; queue = [ done | running | pending ]
                                          kRunningIdx ─┘   kPendingIdx ─┘
```

A `Client` is one socket and one array with two indices ([queue handling][un-resume]). Requests before `kRunningIdx` are finished, those up to `kPendingIdx` are on the wire, and the rest wait. A response always belongs to `queue[kRunningIdx]`. [Pipelining](./concepts.md#persistent-connections-and-pipelining) is then only a limit on `kPendingIdx - kRunningIdx`, and the finished prefix is spliced off after 256 entries.

`resume()` is the only scheduler. Every event (socket readable, response complete, connection open, request added) calls it, and it loops until no transition applies ([`_resume`][un-resume2]). A re-entrancy flag makes nested calls no-ops.

---

## Architecture & I/O boundary

- **llhttp is [sans-I/O](./concepts.md#sans-io) and callback-shaped.** `llhttp_execute(parser, data, len)` borrows the caller's bytes for the call. The parser holds a `span` pointer into them only while the call runs.
- **It is not re-entrant.** Node records the hazard next to a workaround: "The llhttp parser is not reentrant. JS that runs in a parser callback can make the socket emit 'data' synchronously" ([`socketOnData`][node-reentrant]). It now sets a flag around `execute` and pushes late data back. Undici keeps one global `currentParser` and asserts it is null on entry ([`execute`][un-exec]).
- **undici runs llhttp as WebAssembly.** Input is copied into WASM memory, rounded up to 4 KiB, and body slices are then cut from the original buffer rather than the copy ([`execute`][un-exec]). One WASM instance serves all connections, which works because parsing never suspends.
- **uWebSockets fuses parser and socket.** The parser returns a sentinel pointer for "error", or a pointer different from the socket it was given when a callback closed or upgraded it ([`fenceAndConsumePostPadded`][uws-fence]).
- **Bun separated them again.** Its `http1` crate is headed "HTTP/1.1 framing without I/O. Parts derive from picohttpparser, llhttp and uWebSockets", forbids `unsafe` and denies slice indexing, because "a panic aborts the process" ([`lib.rs`][bun-lib]). Its callback interface makes the re-entrancy hazard a type: each callback consumes the connection and returns `Option<Self>`, and "A call that returns `None` ends the read, and may have dropped the parser" ([`Connection`][bun-conn]).

---

## HTTP/1.1 parsing & framing

### Strictness, and the CVE behind each flag

llhttp is strict by default and has eleven leniency bits ([`LENIENT_FLAGS`][ll-lenient]). Most of them name a behaviour that was once the default and was then reported as [request smuggling](./concepts.md#request-smuggling).

| Leniency bit                                | What it re-enables                                     | The report behind the strict default                                                                                                                                                                      |
| ------------------------------------------- | ------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `HEADERS`                                   | space before the colon, `obs-fold`, any byte in values | space before colon: [CVE-2021-22959][nb-2110]; folded `Transfer-Encoding`: [CVE-2022-32215][nb-2207] and its bypass [CVE-2022-32213][nb-2209]; a space before `Content-Length`: [CVE-2024-27982][nb-2404] |
| `CHUNKED_LENGTH`                            | `Transfer-Encoding` together with `Content-Length`     | "Since llhttp 9, we go for the stricter approach and treat this as an error" ([source][ll-te-cl])                                                                                                         |
| `TRANSFER_ENCODING`                         | a coding after `chunked`                               | [CVE-2019-15605][nb-2002], [CVE-2022-32213][nb-2207]; second field ignored: [CVE-2020-8287][nb-2101]                                                                                                      |
| `OPTIONAL_LF_AFTER_CR`                      | CR alone ends a line                                   | [CVE-2023-30589][nb-2306]; `\r\n\rX` ends the head: [CVE-2025-23167][nb-2505]                                                                                                                             |
| `OPTIONAL_CR_BEFORE_LF`                     | LF alone ends a line                                   | [CVE-2022-32214][nb-2207], [CVE-2022-35256][nb-2209]                                                                                                                                                      |
| `OPTIONAL_CRLF_AFTER_CHUNK`                 | next chunk without CRLF                                | none found for llhttp; the same leniency was [CVE-2025-43859](./sans-io.md#h11) in h11                                                                                                                    |
| `SPACES_AFTER_CHUNK_SIZE`                   | blanks after the size                                  | none found                                                                                                                                                                                                |
| `KEEP_ALIVE`, `DATA_AFTER_CLOSE`, `VERSION` | bytes after `Connection: close`; unknown versions      | none found; the README cites cache poisoning for the first                                                                                                                                                |
| `HEADER_VALUE_RELAXED`                      | control characters except NUL, CR, LF                  | not a smuggling vector by its own documentation; kept for `fetch` parity ([README][ll-relaxed])                                                                                                           |

Two entries in the history are not leniency but omission. Chunk extensions were skipped without validation ([CVE-2021-22960][nb-2110]) and then, once validated, were unbounded: "The server reads an unbounded number of bytes from a single connection, exploiting the lack of limitations on chunk extension bytes", past every body limit ([CVE-2024-22019][nb-2402]). Node's `insecureHTTPParser` sets all bits but the last at once ([`kLenientAll`][node-lenient]), so a user who needs one tolerated quirk opens every hole in the table.

### One framing decision, taken in one place

After the header block, `llhttp__after_headers_complete` returns one of six codes: no body, upgrade, chunked, length, until-EOF, or invalid ([function][ll-after]). For a request with a `Transfer-Encoding` whose last coding is not `chunked` it returns invalid; for a response it returns until-EOF. That matches [RFC 9112 §6.3][rfc9112-63]. The decision needs three inputs the bytes do not contain: whether this side is parsing requests, the method the response answers, and whether the caller accepts an upgrade.

### What the two parsers accept

The table is the result of compiling both parsers from the reviewed revisions and feeding them the same bytes in one read.

| Input                                     | llhttp 9.5.0, no lenient flags | uWebSockets `830999c9`                   |
| ----------------------------------------- | ------------------------------ | ---------------------------------------- |
| `Transfer-Encoding` with `Content-Length` | rejected                       | rejected                                 |
| two equal `Content-Length` fields         | rejected                       | accepted (allowed by [§6.3][rfc9112-63]) |
| two `Host` fields                         | accepted; left to the caller   | rejected                                 |
| absolute-form target                      | accepted                       | rejected                                 |

[§3.2.2][rfc9112-322] says a server MUST accept absolute-form; uWebSockets only takes a target that starts with `/`, or `OPTIONS *` ([`consumeRequestLine`][uws-line]).

### What a limit must not hide

`maxHeadersCount` used to truncate. Node dropped the excess fields from `req.headers` but still framed the body by them, so "`Content-Length` can be hidden from userland while the request body is still delivered". A proxy that rebuilt the header block from what it could see sent a body without a length ([CVE-2026-58044][nb-2607]). The fix rejects the message ([`TrackHeaderPair`][node-pairs]). Exceeding a limit has to fail the message, never shorten it.

---

## HTTP/2

- **Node** wraps nghttp2 and adds its own accounting, because the library bounds frames but not what the host retains. `maxSessionMemory` (10 MB) counts streams, compression tables, header blocks held by open streams, queued output, undrained input, and unacknowledged PING and SETTINGS; when it is exceeded "the session stops reading from the socket" ([docs][node-h2mem]). The last items were added by CVEs in 2026: header blocks retained by streams escaped the budget ([CVE-2026-56846][nb-2607]), and so did inbound DATA ([CVE-2026-143936][node-cl-143936]). Each queued DATA chunk is now charged 128 bytes on top of its payload, "so that a peer sending many tiny DATA frames cannot make a session retain an unbounded amount of memory" ([constant][node-h2const]).
- **Windows are large by default**: 32 MiB per connection and 4 MiB per stream ([constants][node-h2const]). Undici overrides the connection window to 512 KiB ([docs][un-docs]).
- **Re-entrancy again.** Calling `nghttp2_session_mem_send` from inside `mem_recv` was a use-after-free ([CVE-2026-56848][nb-2607]).
- **undici does not wait for SETTINGS.** It dispatches up to 100 streams at once on a new connection, because RFC 9113 §6.5.2 recommends that servers allow that many, and retries a `REFUSED_STREAM` once. Requests whose body cannot be replayed wait ([comment][un-h2-100]). A request refused by GOAWAY is replayed once ([`MAX_GOAWAY_REPLAY_ATTEMPTS`][un-goaway]); before that cap existed, a server that refused everything drove an endless reconnect loop ([CVE-2026-137987][un-137987]).
- **uWebSockets** has no HTTP/2 in the tree reviewed.

See [nghttp2](./nghttp2.md) for the framing library itself.

---

## TLS & ALPN

Neither runtime implements TLS; Node uses OpenSSL and Bun uses BoringSSL. What they teach is about the identity attached to a connection:

- An undici `Client` binds its connection to one server name. If the next queued request has another, the client waits for running requests, then destroys the connection; an attempt still in progress for the old name is discarded even if it succeeds, because "The server proved its identity for another name than the one the queued requests are for: never send them on this connection" ([`connect`][un-servername]). The rule was sharpened after a server name was reused across redirects ([CVE-2026-141996][un-141996]).
- Session caches have the same problem one level down. A TLS session resumed under another name skips certificate verification: [CVE-2026-48934][nb-2606] and [CVE-2026-58040][nb-2607] are both cases in Node. The session cache key must contain every option that affects verification.
- Proxy wrappers in undici dropped TLS options four separate times; the latest is [CVE-2026-139849][un-139849].

`socket.alpnProtocol === 'h2'` selects the codec after the handshake ([`connect`][un-servername]). See [ALPN](./concepts.md#alpn).

---

## Connection lifecycle

### Trimming the keep-alive hint

A server that closes an idle connection after T seconds and a client that reuses it at T race: the request crosses the FIN, and the client cannot tell whether it was processed. When the server announces `Keep-Alive: timeout=N`, undici therefore uses `min(N·1000 − keepAliveTimeoutThreshold, keepAliveMaxTimeout)` and does not reuse the connection at all if the result is not positive ([code][un-ka]).

| Setting                     | undici          | Node client `Agent`             | Node server                                   | Bun client         |
| --------------------------- | --------------- | ------------------------------- | --------------------------------------------- | ------------------ |
| idle timeout without a hint | 4 s             | none (option `timeout`)         | 65 s                                          | n/a                |
| margin                      | subtract 2 s    | subtract 1 s                    | hold 1 s longer than announced                | subtract 2 s       |
| ceiling on the hint         | 600 s           | the agent's own timeout         | n/a                                           | not checked        |
| source                      | [docs][un-docs] | [`keepSocketAlive`][node-agent] | [defaults][node-defaults], [buffer][node-buf] | [constant][bun-ka] |

The Node server closed idle connections after 5 seconds until version 27, when the default became 65 ([docs][node-65]). The 5-second figure is still repeated widely.

### The margin is not enough

Undici found three more holes in idle reuse, all visible in one function ([`resumeH1`][un-resumeh1]):

1. **A blocked loop hides the timer.** If the thread was busy past the deadline, neither the timer nor the FIN has been processed when the next request is dispatched. The client compares the clock before reuse.
2. **Bytes on an idle connection are an attack.** A server, or whoever controls it, can send a complete response before any request exists; the next request on the socket then receives it ([CVE-2026-6733][un-6733]; Node's agent had the same bug, [CVE-2026-48931][nb-2606]). Undici now yields one poll phase before reuse, so pending bytes, FIN or RST surface first. With no request running, any response start is a `SocketError('bad response')`.
3. **Yielding cheaply is hard.** The comment lists the attempts: `setTimeout(0)` cost about 1 ms per sequential reuse, and an unreferenced immediate let poll block for about 500 ms ([comment][un-validate]).

### Timeouts

| Timeout                      | Default                     | What it measures                                                                                  |
| ---------------------------- | --------------------------- | ------------------------------------------------------------------------------------------------- |
| undici `connectTimeout`      | 10 s                        | DNS, TCP and TLS together                                                                         |
| undici `headersTimeout`      | 300 s                       | absolute, from the start of waiting to the final head; 1xx does not restart it ([code][un-1xx])   |
| undici `bodyTimeout`         | 300 s                       | gap between body reads; not counted while the consumer has paused the parser ([code][un-timeout]) |
| node server `headersTimeout` | min(60 s, `requestTimeout`) | absolute, until the head is complete                                                              |
| node server `requestTimeout` | 300 s                       | absolute, until the whole request is received                                                     |
| uWebSockets idle and body    | 10 s                        | re-armed only after 16 KiB/s has been sustained for the window ([code][uws-tput])                 |

Undici's timers above 1 second run on a shared list ticked every 499 ms ([`timers.js`][un-timers]). Node's server goes further and has no per-request timer at all: the list of connections is scanned every 30 seconds ([`connectionsCheckingInterval`][node-defaults], [`checkConnections`][node-check]), so a 60-second limit fires between 60 and 90 seconds. Both trades are sound for limits that exist to stop abuse.

uWebSockets re-arms on throughput, not on progress. A client that sends one byte every nine seconds resets a naive idle timer forever; here it is closed ([`HttpContext.h`][uws-tput]).

### Pipelining and retry

`busy()` states the client's [safety rules](./concepts.md#safe-and-idempotent-methods) in one place ([code][un-busy]): with requests in flight, do not add a non-idempotent one, an upgrade or CONNECT, or one whose body is a stream. The default depth is 1 and the docs restrict higher values to servers that are trusted ([docs][un-docs]). `GET`, `HEAD` and `QUERY` count as idempotent by default ([request][un-idem]).

A connection that dies fails only the head of the pipeline and re-queues the rest ([`onHttpSocketClose`][un-close]). The retry interceptor (5 retries, 500 ms doubling to 30 s, statuses 500, 502, 503, 504 and 429, [defaults][un-retry]) resumes a cut download with a `Range` request, and that ambition produced two request-splitting bugs from stale framing headers ([CVE-2026-16728][un-16728], [CVE-2026-18540][un-18540]).

---

## Memory, buffers & backpressure

- **undici** propagates [backpressure](./concepts.md#backpressure) by return value: `onResponseData` returning false makes the parser callback return `HPE_PAUSED`, and the unparsed tail is pushed back into the socket ([`onBody`][un-onbody]). The corner case is a peer that closes while the parser is paused. An assertion there crashed the process ([CVE-2026-141997][un-141997]), and `finish()` now resumes through the pause to drain what was already received ([`finish`][un-finish]).
- **Node's server** bounds pipelining on both sides. It stops reading when queued response bytes reach the socket's high-water mark, or when 128 requests await a response ([rule][node-128]). The comment explains why the cap must exceed one: the body of the last request is not read while paused, "so there has to be an earlier one that can finish".
- **uWebSockets** has one 16 KiB cork buffer per loop, and per socket only a `std::string` that is empty unless a write was short ([`AsyncSocketData.h`][uws-bp]). A partial head is copied to a fallback string of at most 4 KiB ([limit][uws-max]). The idle cost of a connection is close to the size of its struct.
- **Reads parse in place.** uWebSockets lowercases header names inside the receive buffer and writes a two-byte fence after the data ([fence][uws-fence]). The head handed to the handler is a view that dies when the handler returns.

---

## Limits & hardening

| Limit                | Node server                              | undici                                        | uWebSockets                                                        | Bun server crate                                    |
| -------------------- | ---------------------------------------- | --------------------------------------------- | ------------------------------------------------------------------ | --------------------------------------------------- |
| header bytes         | 16 KiB ([docs][node-maxhdr])             | 16 KiB                                        | 4 KiB ([source][uws-max])                                          | set by the caller                                   |
| header count         | 1000 ([docs][node-count])                | none                                          | 98 (array of 100, [source][uws-max])                               | 198 ([source][bun-198])                             |
| trailers             | in the header budget                     | in the header budget                          | —                                                                  | bounded, checked for framing fields                 |
| interim responses    | n/a                                      | `headersTimeout`                              | n/a                                                                | byte budget across all of them ([source][bun-resp]) |
| response body        | n/a                                      | unlimited (`maxResponseSize`)                 | n/a                                                                | n/a                                                 |
| decompressed body    | n/a                                      | option, off by default ([source][un-maxsize]) | n/a                                                                | n/a                                                 |
| pipelined requests   | 128                                      | 1 in flight                                   | no asynchronous pipelining: connection closed ([source][uws-pipe]) | parked at the next boundary                         |
| HTTP/2 stream resets | burst 1000, rate 33/s ([docs][node-rst]) | n/a                                           | n/a                                                                | not reviewed                                        |

The decompression row is worth a second look. [CVE-2026-84890][un-84890] was closed by adding `maxSize`, and the advisory gives its default as 64 MiB; the source at the reviewed revision has `defaultMaxSize = 0`, which disables the check. The default is [documented][un-dec-doc].

Two generalizations from the advisory lists:

- **A new code path needs the old limits.** Chunk extensions, trailers, interim responses, header blocks held by HTTP/2 streams and decompressed output were each unbounded next to a limit that looked complete.
- **The outgoing direction is half the problem.** Undici's framing CVEs are mostly on the request side: CRLF in method or path ([CVE-2022-31150][un-31150]) and two `Content-Length` values in different letter case ([CVE-2026-1525][un-1525]). It now validates every name and value, refuses `Transfer-Encoding`, `Keep-Alive` and `Upgrade` from the user, and owns `Content-Length` ([`processHeader`][un-process]).

llhttp's advisories appear in Node's security releases.

---

## Performance techniques

**One syscall per wakeup.** uWebSockets corks the socket before parsing and uncorks after the last pipelined request in the read ([`on_data`][uws-ondata]). Every response is formatted directly into the loop's 16 KiB buffer. The three-level order of `write` is "cork-buffer, syscall, socket-buffer" ([`write`][uws-write]). Only one socket may hold the buffer at a time; Bun added a second slot so that a handler resuming for another socket does not push the first onto the slow path ([`LoopData.h`][bun-cork]).

**A parser that only handles complete heads.** `getHeaders` keeps no state between reads. If the head is cut it copies the bytes and starts again on the next read ([fallback][uws-fallback]). Rescanning is quadratic in the number of fragments, but the 4 KiB cap makes the worst case small. That is the condition under which restarting is safe.

**Fences instead of bounds checks.** Writing `\r` and a non-`\n` after the data means every scan stops on its own, and 8-byte loads may run past the end because the loop guarantees padding ([fence][uws-fence]). Field values are scanned eight bytes at a time with the classic `hasLess` bit trick ([scan][uws-swar]).

**A Bloom filter over names** answers "is there a `transfer-encoding`?" without touching the array ([`getHeader`][uws-bloom]). Bun kept the idea as `NameFilter`.

**Budgeting the loop.** The author's comments record the cost of each layer: 210,000 requests per second writing a constant response, 200,000 with corking and formatting, 190,000 with parsing, 180,000 to 190,000 with routing ([comment][uws-budget]). Machine and date are not given. If the ratios still hold, parsing is about 5% of the total (our inference).

**Resuming a cut line.** Bun's response parser remembers what kind of run an incomplete line ended in. If the new bytes belong to the same run they are appended without parsing, so a slow drip costs linear time ([`Run`][bun-resp]). It is the middle ground between llhttp's full state and uWebSockets' none.

**Undici's own numbers** (50 connections, pipelining 10, Node 24.14.1): 20,786 requests per second through `dispatch`, 16,850 through `request`, 13,470 through `pipeline`, 5,438 through `fetch` ([README][un-bench]). The API above the connection costs up to four times what the connection does.

---

## Lessons for `sparkles:http`

1. **Copy llhttp's decisions, not its code shape.** The six-way framing result, the special-header set and the strict defaults are the specification. A fiber-based completion loop can parse whole heads out of an owned buffer, so it does not need per-byte state.
2. **Restart from the last complete line, and cap the head.** uWebSockets shows restarting is safe under a small cap, and Bun shows how to make it linear under a large one.
3. **Do not ship a single "insecure" switch.** If leniency is needed, one flag per behaviour, each with the CVE in its doc comment. `obs-fold`, bare CR and `Transfer-Encoding` with `Content-Length` need no flag at all.
4. **Return the head as data instead of calling back.** Re-entrancy produced crashes or use-after-free in Node, undici and nghttp2 glue. A pull API cannot be re-entered from its own output.
5. **Trim the server's hint by a margin, check the clock before reuse, and treat bytes on an idle connection as fatal.** In a completion loop the last one is cheap: keep a receive armed on idle connections, and any completion, whether data, EOF or error, evicts the connection.
6. **Make body timeouts throughput floors.** Bytes per window, not time since the last byte. A paused consumer must stop the clock.
7. **One output buffer per loop, flushed at the end of the turn.** With io_uring the submission already batches, but formatting pipelined responses into one buffer still removes sends.
8. **Fail on limits; never truncate.**
9. **Compare parsers with each other.** A table like the one above is the start of a corpus.

---

## Strengths

- llhttp: constant memory, any split of input, one place for every framing decision, a public CVE history that doubles as a test plan.
- undici: failure semantics written down in code, with the issue numbers.
- uWebSockets: the shortest path from readable event to write that is still recognizably HTTP.
- Bun's `http1`: the framing layer has no I/O, no `unsafe` and no panics.

## Weaknesses

- llhttp's callbacks deliver fragments, so every embedder writes its own reassembly and its own header limits. Node's truncation bug lived there.
- undici's client is a state machine spread over symbols on a socket object; most of its 2026 assertions fired in combinations of pause, close and upgrade.
- uWebSockets does not accept absolute-form.
- Node's defaults serve compatibility: `headersTimeout` can fire half a minute late, and HTTP/2 windows are large.

## Key design decisions and trade-offs

| Decision                                     | Benefit                                       | Cost                                                     |
| -------------------------------------------- | --------------------------------------------- | -------------------------------------------------------- |
| Generate the parser from a graph (llhttp)    | grammar changes do not cost performance       | generated C is unreadable; a toolchain to maintain       |
| Callbacks with partial spans                 | no buffering in the parser                    | reassembly and limits in every embedder; re-entrancy     |
| Parse complete heads only (uWebSockets)      | the simplest fast path; views into the buffer | needs a hard cap; rescans fragments                      |
| Cork per loop, not per socket                | one buffer for all connections                | only one writer at a time; nested handlers need a second |
| Subtract a margin from the keep-alive hint   | most reuse races disappear                    | shorter reuse; hints of 2 s or less disable it           |
| Yield one poll phase before reusing a socket | poisoned responses and FIN are seen first     | latency on every sequential reuse                        |
| Scan connections every 30 s (Node)           | no timer per request                          | limits are approximate                                   |

## Sources

- Repositories at the revisions in the table; llhttp's bundled C from the reviewed Node tree.
- Node.js security release posts, 2020 to 2026, for the CVE descriptions.
- Undici's advisories on GitHub.
- The parser comparison was run for this page with GCC 16.2 on x86-64: `llhttp_execute` with a zero `lenient_flags`, and `uWS::HttpParser::consumePostPadded` with a counting handler. Input splits were not varied.

<!-- References -->

[nodejs/llhttp]: https://github.com/nodejs/llhttp
[nodejs/node]: https://github.com/nodejs/node
[nodejs/undici]: https://github.com/nodejs/undici
[uNetworking/uWebSockets]: https://github.com/uNetworking/uWebSockets
[oven-sh/bun]: https://github.com/oven-sh/bun
[ll-why]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L6-L10
[ll-maint]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L41-L53
[ll-perf]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L30-L39
[ll-verify]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L55-L61
[ll-field]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L655-L663
[ll-sse]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/deps/llhttp/src/llhttp.c#L2285-L2307
[ll-props]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L236-L254
[ll-cb]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/native/api.h#L37-L46
[ll-lenient]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/constants.ts#L71-L83
[ll-te-cl]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L596-L622
[ll-relaxed]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L399-L407
[ll-after]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/native/http.c#L29-L113
[node-32]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/src/node_http_parser.cc#L84-L88
[node-lenient]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/src/node_http_parser.cc#L90-L106
[node-pairs]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/src/node_http_parser.cc#L1181-L1199
[node-reentrant]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/lib/internal/http/server.js#L1125-L1149
[node-defaults]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/lib/internal/http/server.js#L623-L673
[node-check]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/lib/internal/http/server.js#L904-L925
[node-128]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/lib/internal/http/server.js#L138-L145
[node-agent]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/lib/internal/http/agent.js#L677-L711
[node-65]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/api/http.md#L2037-L2048
[node-buf]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/api/http.md#L2068-L2084
[node-maxhdr]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/api/http.md#L3920-L3923
[node-count]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/api/http.md#L1942-L1950
[node-h2mem]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/api/http2.md#L2931-L2946
[node-rst]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/api/http2.md#L2995-L2997
[node-h2const]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/src/node_http2.h#L39-L58
[node-cl-143936]: https://github.com/nodejs/node/blob/df3db6bc61be4f2f9d2115c2086147131743f55a/doc/changelogs/CHANGELOG_V26.md#L295
[un-docs]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/docs/docs/api/Client.md#L45-L100
[un-dec-doc]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/docs/docs/api/Interceptors.md#L223-L226
[un-exec]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L331-L390
[un-onvalue]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L530-L563
[un-1xx]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L683-L687
[un-ka]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L705-L721
[un-onbody]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L749-L780
[un-finish]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L392-L440
[un-timeout]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L855-L876
[un-busy]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L948-L986
[un-close]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L1032-L1077
[un-validate]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L1092-L1111
[un-resumeh1]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h1.js#L1113-L1191
[un-resume]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client.js#L790-L805
[un-resume2]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client.js#L807-L894
[un-servername]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client.js#L661-L675
[un-timers]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/util/timers.js#L3-L40
[un-maxsize]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/interceptor/decompress.js#L82-L83
[un-idem]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/core/request.js#L234-L236
[un-process]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/core/request.js#L542-L585
[un-retry]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/handler/retry-handler.js#L128-L154
[un-h2-100]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h2.js#L352-L361
[un-goaway]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h2.js#L63
[un-bench]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/README.md#L25-L44
[uws-line]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L303-L349
[uws-fence]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L499-L515
[uws-max]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L51-L54
[uws-swar]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L351-L364
[uws-bloom]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L126-L136
[uws-fallback]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L711-L774
[uws-budget]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpContext.h#L157-L161
[uws-ondata]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpContext.h#L154-L190
[uws-pipe]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpContext.h#L196-L200
[uws-tput]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpContext.h#L263-L279
[uws-write]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/AsyncSocket.h#L244-L334
[uws-bp]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/AsyncSocketData.h#L25-L75
[bun-lib]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/lib.rs#L1-L11
[bun-conn]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/request/mod.rs#L35-L40
[bun-198]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/request/head.rs#L16-L18
[bun-resp]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/response.rs#L34-L146
[bun-ka]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http/lib.rs#L327-L328
[bun-cork]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/packages/bun-uws/src/LoopData.h#L54-L73
[nb-2002]: https://nodejs.org/en/blog/vulnerability/february-2020-security-releases
[nb-2101]: https://nodejs.org/en/blog/vulnerability/january-2021-security-releases
[nb-2110]: https://nodejs.org/en/blog/vulnerability/oct-2021-security-releases
[nb-2207]: https://nodejs.org/en/blog/vulnerability/july-2022-security-releases
[nb-2209]: https://nodejs.org/en/blog/vulnerability/september-2022-security-releases
[nb-2306]: https://nodejs.org/en/blog/vulnerability/june-2023-security-releases
[nb-2402]: https://nodejs.org/en/blog/vulnerability/february-2024-security-releases
[nb-2404]: https://nodejs.org/en/blog/vulnerability/april-2024-security-releases
[nb-2505]: https://nodejs.org/en/blog/vulnerability/may-2025-security-releases
[nb-2606]: https://nodejs.org/en/blog/vulnerability/june-2026-security-releases
[nb-2607]: https://nodejs.org/en/blog/vulnerability/july-2026-security-releases
[un-31150]: https://github.com/nodejs/undici/security/advisories/GHSA-3cvr-822r-rqcc
[un-1525]: https://github.com/nodejs/undici/security/advisories/GHSA-2mjp-6q6p-2qxm
[un-6733]: https://github.com/nodejs/undici/security/advisories/GHSA-35p6-xmwp-9g52
[un-84890]: https://github.com/nodejs/undici/security/advisories/GHSA-3xpg-4rpp-hhhm
[un-16728]: https://github.com/nodejs/undici/security/advisories/GHSA-8xcm-r25x-g524
[un-18540]: https://github.com/nodejs/undici/security/advisories/GHSA-r53p-7pc4-xj5r
[un-137987]: https://github.com/nodejs/undici/security/advisories/GHSA-w33r-f3gw-3gch
[un-139849]: https://github.com/nodejs/undici/security/advisories/GHSA-5p8q-mfqp-v63m
[un-141996]: https://github.com/nodejs/undici/security/advisories/GHSA-fgj4-8x8v-fqhm
[un-141997]: https://github.com/nodejs/undici/security/advisories/GHSA-h5rf-4xrf-76mc
[rfc9112-63]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[rfc9112-322]: https://www.rfc-editor.org/rfc/rfc9112#section-3.2.2
