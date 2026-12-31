# hyper (Rust)

The HTTP/1.1 and HTTP/2 engine under most of the Rust ecosystem: a pair of per-version connection state machines that own no socket, no runtime and no TLS, with the connection pool moved out to a separate crate in 1.0.

| Field                | Value                                                                                                                                                                 |
| -------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language             | Rust                                                                                                                                                                  |
| License              | MIT (hyper, h2, hyper-util); MIT or Apache-2.0 (httparse, http, reqwest)                                                                                              |
| Repository           | [hyperium/hyper], [hyperium/h2], [seanmonstar/httparse], [hyperium/hyper-util], [hyperium/http], [seanmonstar/reqwest]                                                |
| Documentation        | [`docs/VISION.md`][vision], [`docs/ROADMAP-1.0.md`][roadmap1], [docs.rs/hyper](https://docs.rs/hyper/1.13.1/hyper/)                                                   |
| Key authors          | Sean McArthur and the hyperium maintainers                                                                                                                            |
| Reviewed revisions   | hyper `600df4ee` (1.13.1), h2 `39a3c7c3` (0.4.21), httparse `d84af962` (1.10.1), hyper-util `e391fbb9` (0.1.23), http `a80bfdaa` (1.6.0), reqwest `eb60d768` (0.13.6) |
| I/O model            | Poll-based `Read`/`Write` traits supplied by the caller; one future per connection                                                                                    |
| HTTP/1.1 parser      | httparse for heads, a private state machine for chunked bodies                                                                                                        |
| Related in this tree | [Pingora](./pingora.md), [sans-I/O designs](./sans-io.md), [HTTP/1 parsing](./http1-parsing.md), [HPACK](./hpack.md), [security](./security.md)                       |

> [!NOTE]
> **Latest release:** hyper `1.13.1`, December 7, 2026 ([changelog][hy-cl-1131]). All line references below are to the reviewed revisions in the table.

---

## Overview

### What it solves

hyper turns a byte stream that somebody else opened into a sequence of typed requests and responses, and back. It handles message framing, keep-alive, `Expect`, upgrades, chunked bodies, header limits and the HTTP/2 stream machinery. It does not resolve names, open sockets, speak TLS, follow redirects or pool connections. Those live in hyper-util and reqwest.

The stack divides as follows, and the division is the most useful thing about it for a new design:

| Crate        | Owns                                                                                 | Allocates |
| ------------ | ------------------------------------------------------------------------------------ | --------- |
| `http`       | `Request`, `Response`, `HeaderMap`, `Uri`, `Method`: types only                      | yes       |
| `httparse`   | Head and chunk-size parsing, push style, into a caller-provided array                | never     |
| `h2`         | All of HTTP/2 including HPACK, over `tokio::io` traits                               | yes       |
| `hyper`      | HTTP/1.1 connection state, body framing, a uniform client/server connection API      | yes       |
| `hyper-util` | Tokio adapters, protocol auto-detection, Happy Eyeballs, the pool(s), graceful drain | yes       |
| `reqwest`    | TLS, redirects, retries, cookies, decompression, total and per-read timeouts         | yes       |

### Design philosophy

The charter is one sentence: "hyper is a protective and efficient HTTP library for all" ([`VISION.md`][vision-charter]). "Protective" is defined as strict by default with explicit opt-outs, and the option names show it: every leniency on the HTTP/1 client builder defaults to `false`.

The second principle is about boundaries. The vision lists TLS, routing and cookies as non-goals and states that "a user brings their own runtime and IO to work with hyper" ([`VISION.md`][vision-io]). Version 1.0 took that further and removed the high-level `Client` and `Server` that 0.14 had shipped. The [1.0 roadmap][roadmap1-problems] gives three reasons, each about an abstraction that had been frozen too early:

- **`Accept` was too easy to misuse.** With TLS inside it, "a slow TLS handshake can affect all other new connections waiting for it to finish".
- **`Connect` was not stable.** ALPN and proxies kept adding information that a connector had to accept or report.
- **The pool was not general.** It "could be made more general or composable", people wanted more customisation, and it was not clear how to expose it.

hyper 1.x therefore has a [connection-level API per version][roadmap1-split]: `client::conn::http1`, `client::conn::http2`, `server::conn::http1`, `server::conn::http2`. Each returns two halves: a handle for sending requests and a `Connection` future that the caller must drive.

---

## How it works

```text
caller's task                          connection future (spawned by the caller)
─────────────                          ─────────────────────────────────────────
SendRequest ──mpsc + `want` signal──▶  Dispatcher ── Conn ── Buffered<T> ── T: Read + Write
     ▲                                     │          │         │
     └──────── oneshot response ◀──────────┤       role.rs    ReadStrategy / WriteBuf
Incoming body ◀── 1-slot channel ──────────┘     decode.rs / encode.rs
```

For HTTP/1 the [`Dispatcher`][disp-struct] pairs a protocol connection with a message source: a `Service` on the server, a channel on the client. [`poll_loop`][disp-loop] runs read, write and flush in that order up to 16 times and then yields to the executor. The comment is candid: "16 was chosen arbitrarily, as that is number of pipelined requests benchmarks often use".

[`Conn`][conn-state] holds the state. Reading is `Init`, `Continue`, `Body`, `KeepAlive` or `Closed`; writing is the same without `Continue`; keep-alive is `Idle`, `Busy` or `Disabled`. The connection becomes reusable only when both directions reach `KeepAlive` in the same step ([`try_keep_alive`][conn-tka]). The role types in [`role.rs`][role] supply what differs between client and server: which start line to parse, how to derive the body length, how to turn an error into a response.

HTTP/2 is delegated to the `h2` crate. hyper adds a [bandwidth probe](#adaptive-window-and-keep-alive-pings), a body pump per stream, and the removal of connection-specific headers.

---

## Architecture & I/O boundary

### hyper is not sans-I/O

It is close, and the difference matters. `Conn` is generic over the transport, so tests feed it byte arrays, but the state machine calls `poll_read` and `poll_write` itself. The protocol logic, the buffer policy and the I/O schedule are one object. A [sans-I/O](./concepts.md#sans-io) core would return "need more bytes" and "write these" instead. httparse does have that shape: it takes a slice and returns `Partial` or a length, and keeps no state between calls ([`lib.rs`][hp-push]).

### The `rt::Read` and `rt::Write` traits

hyper 1.0 refused to put Tokio's traits in its public API and defined its own. The source argues with itself in a comment ([`src/rt/io.rs`][rt-io]):

> New IO traits? What?! Why, are you bonkers? […] 4. Able to add completion-based (uring) IO eventually. Frankly, the last point is the entire reason we're doing this. We want to have forwards-compatibility with an eventually stable io-uring runtime.

What shipped is a poll interface with a better cursor. [`poll_read`][rt-read] takes a `ReadBufCursor`, a write-only view of possibly uninitialised memory that hyper lends for the duration of the call. [`Write`][rt-write] has `poll_write`, `poll_write_vectored` and `is_write_vectored`, the last defaulting to `false`.

### Why this does not reach io_uring

A completion-based read needs the buffer from submission to completion, across suspensions and across cancellation. A lent slice ends with the poll call. The traits left room for a new method, and as of the reviewed revision none exists. The runtimes that tried to bridge the gap show the cost.

**Copying adapter.** [monoio-compat][mo-safe] gives the runtime an owned 8 KiB buffer per direction and copies between it and hyper's slice. Every byte is copied once more than under a readiness loop, and the in-flight operation is a boxed future.

**Pointer adapter.** The unsafe variant submits hyper's pointer and trusts the caller to pass the same buffer on the next poll. The monoio README explains why that breaks ([important note][mo-readme]):

> Inside the `h2`, it will try to send a data frame with `poll_write`, and if it get `Pending`, it will assume the data not be sent yet. If there is another data frame with a higher priority, it will `poll_write` the new frame instead. But the old data frame will be sent with our wrapper.

`Pending` means "nothing happened" to a poll-based writer and "it is happening" to a completion-based one. No signature change fixes this. It is a difference in when the decision about the next bytes is final.

**Fork.** [monoio-http][mh-dec] wrote its own HTTP/1 codec over owned buffers, still using httparse, and carries a [copy of the `h2` crate][mh-h2] with the I/O rewritten. Its last commit is from November 2024.

The lesson for `sparkles:http` is that the write side needs a commit point: once bytes are handed to a `send`, the scheduler may no longer reorder or retract them. Everything before that point can stay a queue of frames. h2 already almost works this way, since it holds [one large DATA frame in flight](#scheduling) and re-queues only what it has not yet given to the codec.

---

## HTTP/1.1 parsing & framing

### Heads

httparse is `no_std`, allocates nothing, and writes borrowed names and values into an array the caller provides, which may be uninitialised ([`parse_with_uninit_headers`][hp-uninit]). It is stateless. On `Partial` the caller must retry from the first byte, and the documentation warns that "In streaming code, if this returns `Status::Partial`, avoid retry loops on a growing buffer without size/time limits; CPU usage may grow fast" ([`lib.rs`][hp-warn]).

hyper closes that quadratic hole with a cheap pre-check. After a partial parse it remembers how many bytes it had and, on the next read, only [scans the new bytes for a blank line][role-fast], starting three bytes back. It re-runs the parser once the terminator is present. On success it:

1. records each name and value as a pair of indices rather than slices;
2. freezes the consumed part of the read buffer into a refcounted `Bytes`;
3. turns each value into a [sub-slice of that buffer][role-headers], without copying or re-validating.

The header arrays live on the stack uninitialised, which the source credits with ["a good ~5% on pipeline benchmarks"][role-uninit]. The price of step 3 is that one retained header value pins the whole head's buffer.

httparse is lenient in four ways a security review should know. It accepts a bare LF as a line terminator in the [start line][hp-newline] and [after header fields][hp-hdr-lf], it skips empty lines before the message, it lets bytes above `0x7F` through in the URI if they are valid UTF-8, and it accepts obsolete text in values. It rejects a lone CR, whitespace before the colon, obsolete line folding, and any version other than 1.0 and 1.1. The [config flags][hp-config] can relax the rejections; nothing can tighten the bare LF.

### Body length

[RFC 9112 section 6.3][rfc-63] gives eight ordered rules. hyper implements them twice, because requests and responses differ in the failure cases.

| Rule                                     | Server, decoding a request ([`role.rs`][role-headers])                                       | Client, decoding a response ([`role.rs`][role-cli-len])                         |
| ---------------------------------------- | -------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| 1. HEAD, 1xx, 204, 304                   | not applicable                                                                               | zero; 101 is zero plus upgrade; other 1xx are skipped and the parser runs again |
| 2. 2xx to CONNECT                        | marks the request as wanting an upgrade                                                      | zero plus upgrade                                                               |
| 3. Both `Transfer-Encoding` and length   | [length dropped in either order][role-tecl]                                                  | length dropped                                                                  |
| 4. `Transfer-Encoding`, chunked last     | chunked                                                                                      | chunked                                                                         |
| 4. `Transfer-Encoding`, chunked not last | [error, status 400][role-te-final]                                                           | read until close                                                                |
| 4. `Transfer-Encoding` on HTTP/1.0       | [error][role-te10]                                                                           | error                                                                           |
| 5. Invalid or conflicting length         | [error][role-cl]; repeated equal header lines collapse, a one-line list such as `5, 5` fails | error; a list of equal values is accepted                                       |
| 6. Valid length                          | that length                                                                                  | that length                                                                     |
| 7. Request with neither                  | zero                                                                                         | not applicable                                                                  |
| 8. Response with neither                 | not applicable                                                                               | read until close                                                                |

Three details are easy to get wrong and each one is here because hyper got it wrong first:

- **Digits only.** [`from_digits`][hdr-digits] exists because the standard `u64` parser accepts a leading `+`. That was [CVE-2021-32715][rs-0078].
- **Every `Transfer-Encoding` line counts.** Only the last coding of the last line decides. Treating some multi-line combinations as chunked when they should be refused was [CVE-2021-21299][rs-0020].
- **A request is never delimited by close.** The server branch has no path that yields the close-delimited length. Pingora had one until 2026, see [its framing history](./pingora.md).

[`is_chunked`][hdr-chunked] looks at the final coding. Lengths are a `u64` with [two sentinels at the top][body-len], which keeps the type to one word.

### Chunked decoder

The decoder is a byte-driven state machine with [thirteen states][dec-states]. Framing bytes are read one at a time from the buffer; body bytes are returned as slices of it.

| State                      | Accepts                              | Rejects                                                           |
| -------------------------- | ------------------------------------ | ----------------------------------------------------------------- |
| `Start`                    | one hex digit                        | anything else, so an empty size is an error rather than zero      |
| `Size`                     | hex digits, space or tab, `;`, CR    | [overflow of `u64`][dec-overflow], checked on multiply and on add |
| `SizeLws`                  | space or tab, `;`, CR                | a digit after whitespace                                          |
| `Extension`                | anything up to CR                    | [a bare LF][dec-ext]; more than 16 KiB of extensions in total     |
| `SizeLf`                   | LF                                   | anything else                                                     |
| `Body`, `BodyCr`, `BodyLf` | the counted bytes, then CR, then LF  | end of input inside a chunk, any other byte after the data        |
| `Trailer`, `TrailerLf`     | trailer bytes, buffered for httparse | more than 16 KiB or more than the header count limit              |
| `EndCr`, `EndLf`, `End`    | the final CRLF                       | anything else                                                     |

The extension rule shows how framing strictness should be reasoned about. hyper ignores extensions, so a stray LF in one is harmless to it. It rejects them anyway because "some implementations may not check for the CR, so to save them from themselves, we reject extensions containing plain LF as well" ([`decode.rs`][dec-ext-quote]). The peer that disagrees is what makes [request smuggling](./concepts.md#request-smuggling) possible.

The [16 KiB extension budget][dec-limit] is for the whole body, not per chunk. One-byte chunks that each carry a small extension would otherwise make a peer send far more overhead than data without ever tripping a limit. It was added in [1.1.0][hy-cl-110]. Received [trailers](./concepts.md#trailers) are bounded by count and bytes but [not filtered by name][dec-trailer-todo]; the source has a TODO asking whether framing fields should be refused.

### Encoding

[`set_length`][role-setlen] is the outgoing counterpart. A `GET`, `HEAD` or `CONNECT` whose body length is unknown is sent without a body and without framing headers. Older versions wrote body bytes with no framing at all, which a server reads as the next request ([CVE-2020-35863][rs-20-0008]). A user-supplied `Transfer-Encoding` that lacks `chunked` gets it appended, and a `Content-Length` next to it is removed.

The [encoder][enc-chain] wraps each body chunk in a `Chain` of size line, data and CRLF, so body bytes are not copied. The [last chunk][enc-end] and the terminator are merged into one buffer. Bodies longer than the declared length are truncated and shorter ones fail the connection. Outgoing trailers are sent only if the message announced them and they [pass a deny list][enc-trailers].

Header names go out in lower case by default. Two options restore other forms: title case, and [original case][role-case], for which the received spelling is kept in a side map.

---

## HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

### Data structures

A connection's streams live in one [`Store`][h2-store]: a slab plus an index map from stream id to slot. A key is the slot number together with the stream id, so a stale key is detected after the slot is reused. Every queue in the crate (ready to send, waiting for capacity, waiting to open, waiting for accept, pending window update, pending reset expiry) is an [intrusive linked list][h2-queue] threaded through fields of the [`Stream`][h2-stream] struct, with a flag that makes insertion idempotent. Frames waiting on a stream form a list inside [one slab per connection][h2-buffer].

The result is that a stream costs one slab slot however many queues it is on, and that queue operations never allocate. This maps directly to a bounded D design.

Everything is guarded by [two mutexes per connection][h2-locks], one for stream state and one for the send buffer, because user handles on other threads touch both. In a runtime where a connection's fibers are pinned to one worker, neither lock is needed.

### Scheduling

[`pop_frame`][h2-pop] takes the first stream from the send queue, emits one frame of at most the peer's frame size and the available window, and puts the stream at the back. That is round robin per frame. Connection-level window is handed out first come, first served, and a comment asks ["Should prioritization factor into this?"][h2-prio-todo]. RFC 7540 priorities are parsed and dropped, and RFC 9218 is absent; see [stream priority](./concepts.md#stream-priority).

The codec keeps a [16 KiB write buffer][h2-fw-buf]. DATA payloads above 256 bytes (vectored) or 1024 bytes (not) are chained rather than copied, and only one such frame may be outstanding. When the write finishes, the unsent remainder of a large user buffer is [reclaimed][h2-reclaim] and pushed to the front of its stream's queue. There is thus roughly one `writev` per large DATA frame, not one per flush.

### Flow control

[`FlowControl`][h2-flow] tracks two signed numbers: the window as the peer sees it, and the part the application has made available. A WINDOW_UPDATE is sent only when at least half of the window is unclaimed. The window can go negative after a SETTINGS change, as [section 6.9.2][rfc-692] requires.

The receive side is where leaks happen. DATA for a stream that has been reset still counts against the connection, so it must be [released without reaching the user][h2-ignore]. Version 0.4.14 fixed [three separate leaks][h2-cl-0414]: padded DATA after a reset, cancellation after reserving capacity, and DATA after GOAWAY. Each ended the same way, with a connection whose window shrank until nothing moved.

hyper's own body pump had the mirror-image bug. It reserved a byte of send capacity before asking the body for data. The fix explains ([`src/proto/h2/mod.rs`][hy-h2-pipe]):

> Reserving capacity speculatively (even a single byte) pins that capacity on the connection-level window, which can deadlock a second stream

It now polls the body first and reserves only when a chunk is in hand.

### HPACK

The [decoder's dynamic table][h2-hp-dec] is a deque of headers whose bytes are refcounted, so inserting is a reference copy. The [encoder's index][h2-hp-table] is a robin-hood hash over the same slots. Four choices are worth copying or avoiding:

- The encoder caps its table at [4 KiB whatever the peer allows][h2-hp-cap]. A large peer setting is an offer, not an obligation.
- Values larger than three quarters of the table, sensitive values and [a list borrowed from nghttp2][h2-hp-skip] are not indexed.
- [`encode_str`][h2-hp-str] always applies Huffman coding, even when the result is longer than the input. A length comparison would be cheap.
- The "never indexed" bit is [lost on decode][h2-hp-never], so a proxy built on h2 cannot forward it as [RFC 7541 requires][rfc-7541-6].

The Huffman decoder uses a [12-bit table of `u32`][h2-hp-huff] that yields one or two symbols per lookup, with a byte-wise fallback for long codes.

### Adaptive window and keep-alive pings

[`ping.rs`][hy-ping] can size the window from a [bandwidth-delay estimate][hy-ping-doc]. When data arrives and no ping is outstanding it sends one and counts the bytes until the acknowledgement. If the count reaches two thirds of the current estimate and the measured bandwidth has grown, the estimate becomes twice the count, up to a [16 MiB ceiling][hy-bdp]. Probes start 100 ms apart, speed up after growth and back off by four when the estimate is stable. It is off by default; the default is a fixed 2 MiB stream and 5 MiB connection window on the client.

The same object sends keep-alive pings. h2 allows one library ping and one user ping at a time and holds [a single pending acknowledgement][h2-ping] rather than a queue, so a PING flood cannot grow memory.

---

## TLS & ALPN

hyper has no TLS and never sees [ALPN](./concepts.md#alpn). The caller hands over a decrypted stream and picks the version by picking the constructor. On the server, hyper-util's [auto mode][hu-auto] reads the first bytes, compares them with the HTTP/2 preface, and replays them into the chosen state machine. An HTTP/1 connection that receives the preface reports a [distinct error][conn-preface] so that a caller can do the same.

reqwest supplies the policy. It offers `h2` and `http/1.1`, wraps rustls or the platform library behind one connection type, and reports [the negotiated protocol][rq-alpn] to the pool, which decides whether the connection is exclusive or shared. Certificate handling is discussed in [TLS](./tls.md).

The TLS layer also decides hyper's write strategy without knowing it. reqwest forwards [`is_write_vectored`][rq-vectored] from the inner stream, and that one bit selects between queueing and flattening body buffers.

---

## Connection lifecycle

### The "legacy" pool

The pool from 0.14 lives on as [`hyper_util::client::legacy`][hu-legacy], with the comment "Publicly available, but just for legacy purposes. A better pool will be designed."

| Property       | Behaviour                                                                                                                     |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------- |
| Key            | [`(Scheme, Authority)`][hu-key]; no address, proxy, or TLS configuration                                                      |
| State          | [One mutex][hu-inner] over idle lists, waiters, and the set of keys with an HTTP/2 connect in progress                        |
| Checkout order | [Last in, first out][hu-pop], skipping closed and expired entries                                                             |
| Return         | [Straight to the oldest live waiter][hu-put], otherwise to the idle list; returned by the destructor of the checked-out value |
| Limits         | [Idle timeout 90 s, idle connections per host unlimited][hu-defaults]; no limit on total connections at all                   |
| Timer          | Idle entries are swept by a task [only if a timer was supplied][hu-timer]; otherwise they expire when next looked at          |
| HTTP/1 return  | Only [once the dispatcher is ready again][hu-h1ready], which means the response body has been read                            |
| HTTP/2         | One entry per key, handed out as clones; [concurrent connects to the same key are serialised][hu-connlock]                    |

**Checkout races connect.** When no idle connection exists the client starts [both at once][hu-race]: it waits for a connection to come back and dials a new one. If a returned connection wins, the dial is not cancelled. It is spawned in the background and its result joins the pool, on the reasoning that the work is mostly paid for.

**Retry.** With `retry_canceled_requests` on, the default, the client [re-sends only if][hu-retry] the dispatcher returned the request unsent and the connection had been reused. The dispatcher can prove the first part: a request still in its channel "was never even started, so it's safe to tell the user that the request was completely canceled" ([`dispatch.rs`][disp-cancel]). A request whose bytes were written and whose connection then closed is not retried, whatever its method. That is stricter than [RFC 9110 requires][rfc-922] for [idempotent methods](./concepts.md#safe-and-idempotent-methods).

reqwest adds a [replay policy](./concepts.md#replay-and-retry) for HTTP/2 only: a remote GOAWAY with NO_ERROR or a remote REFUSED_STREAM is [retried up to twice][rq-retry], if the body can be cloned. Its optional scoped policy has a [budget of 20 % extra load][rq-budget].

### Why it is called legacy, and what replaces it

The old pool hard-codes every policy in one type. The replacement is a set of [small pools that compose][hu-newpool], described in a [2025 post][blog-pools]: `cache` for exclusive connections, `singleton` for one shared connection, `negotiate` to choose between them by ALPN, and `map` to key any of them. They arrived in [0.1.19][hu-cl-0119] and remain unstable. Their first year of fixes is a list of what a pool gets wrong:

- [0.1.21][hu-cl-0121] repaired wake order, readiness and cancellation in `cache`;
- [0.1.22][hu-cl-0122] stopped a cancelled caller of `singleton` from cancelling the connect that others were waiting for;
- the `singleton` source now documents a [baton-passing scheme][hu-singleton], where the task driving the connect passes the role on if it is dropped.

Structured concurrency removes most of this class: a connect that outlives its requester belongs in the pool's scope, not in the first requester's.

### Names, dialling, timeouts

hyper-util resolves with `getaddrinfo` on a [blocking pool][hu-dns]. [Happy Eyeballs](./concepts.md#happy-eyeballs) defaults to the older RFC 6555 shape, a [300 ms head start for the first family][hu-he]. Per-attempt racing in the RFC 8305 style is [opt-in since 0.1.23][hu-he2]. In the default mode the connect timeout is [divided by the number of addresses][hu-ctimeout], so a host with many addresses gets a short attempt on each.

hyper itself has one timeout, `header_read_timeout`, [30 s by default][hy-hrt]. It works only if the caller installed a timer. Without one the default is [silently disabled apart from a warning][hy-time], while an explicit value panics. reqwest has a connect, a total and a per-read timeout, [all unset by default][rq-defaults].

### Graceful shutdown

For HTTP/1, [`disable_keep_alive`][conn-dka] closes an idle connection at once and lets a busy one finish the current exchange. For HTTP/2, h2 sends [GOAWAY in two steps][h2-graceful]: first with the highest possible stream id, then, after a PING round trip, with the real last id, so that requests already in flight are not lost. hyper-util adds a [watcher over many connections][hu-graceful]: signal, then wait until every receiver is gone. It is not cloneable because a clone taken after the signal would miss it. See [graceful shutdown](./concepts.md#graceful-shutdown).

A server connection whose request body was left unread is reused only if the rest [is already buffered or arrives in one read][conn-drain]. Otherwise it is closed. There is no long drain and no configuration.

---

## Memory, buffers & backpressure

**Reading.** Each HTTP/1 connection has one growable buffer that starts [empty][io-init] and is grown to 8 KiB for the first read. The next size is [adaptive][io-adaptive]: a read that fills the target doubles it, and two consecutive reads below half of it halve it, with a floor of 8 KiB. The ceiling is [417,792 bytes][io-max] (8 KiB plus 100 pages). The two-strikes rule keeps one short read from undoing the growth.

Because body chunks are refcounted slices of the read buffer, a slow consumer keeps whole buffers alive. hyper cannot reuse a buffer until every slice is dropped, and `reserve` allocates a new one.

**Writing.** The head goes into an 8 KiB vector. Body buffers are then [queued or flattened][io-strategy]:

| Strategy  | Chosen when               | Behaviour                                                         |
| --------- | ------------------------- | ----------------------------------------------------------------- |
| `Queue`   | the transport is vectored | keep up to [16 buffers][io-list], write with up to 64 I/O vectors |
| `Flatten` | it is not                 | copy everything into the head's vector and write once             |

Both stop accepting body data once the pending bytes reach the maximum buffer size. That is the write half of [backpressure](./concepts.md#backpressure): the dispatcher stops polling the user's body.

**Bodies to the user.** The incoming body channel holds [exactly one chunk][chan]. It also carries demand. The dispatcher does not read from the socket until the receiver has asked, and that same signal is what triggers a lazily written [`100 Continue`][conn-100]: a handler that rejects the request without touching the body never invites the client to send it.

**HTTP/2.** Buffered send data is limited per stream, [1 MiB on the client][h2c-defaults] and [400 KiB on the server][h2s-defaults]. Received data is bounded by the connection window. With 200 streams and the server defaults, the worst case is therefore 1 MiB of received data and about 78 MiB of unsent data for each connection.

---

## Limits & hardening

### Defaults

| Limit                                   | Default                                                  | Source                                                     |
| --------------------------------------- | -------------------------------------------------------- | ---------------------------------------------------------- |
| HTTP/1 header count                     | 100                                                      | [`role.rs`][role-max]                                      |
| HTTP/1 head size                        | the read-buffer maximum, 417,792 bytes                   | [`io.rs`][io-max]                                          |
| HTTP/1 URI length                       | 65,534 bytes                                             | [`role.rs`][role-max]                                      |
| HTTP/1 header read timeout              | 30 s, needs a timer                                      | [`http1.rs`][hy-hrt]                                       |
| Chunk extensions, whole body            | 16 KiB                                                   | [`decode.rs`][dec-limit]                                   |
| Trailers, whole body                    | 16 KiB and the header count                              | [`decode.rs`][dec-limit]                                   |
| HTTP/2 concurrent streams, server       | 200                                                      | [`h2/server.rs`][h2s-defaults]                             |
| HTTP/2 header list, both sides          | 16 KiB via hyper, 16 MiB in bare h2                      | [`h2/server.rs`][h2s-defaults], [`framed_read.rs`][h2-16m] |
| HTTP/2 remotely reset, not yet accepted | 20                                                       | [`proto/mod.rs`][h2-const]                                 |
| HTTP/2 locally caused resets            | 1024                                                     | [`proto/mod.rs`][h2-const]                                 |
| HTTP/2 reset streams remembered         | twice the stream limit, at least 50; otherwise 8192; 5 s | [`connection.rs`][h2-resetmax]                             |
| HTTP/2 empty DATA frames                | 100                                                      | [`proto/mod.rs`][h2-const]                                 |
| HTTP/2 small DATA frame budget          | half the window, at least 25,600                         | [`connection.rs`][h2-budget]                               |
| `HeaderMap` entries                     | 24,576                                                   | [`map.rs`][ht-max]                                         |

The bare-h2 header list value deserves a warning. Its comment calls 16 MiB a sane default taken from Go. Pingora used h2 directly, inherited it, and could be [made to run out of memory by one connection][rs-26-0389].

### Reset accounting in h2

h2 has four separate counters for what is loosely called rapid reset, each added after a different attack:

1. **Streams reset by the peer before the application accepted them** ([`recv_reset`][h2-recvreset]). The normal concurrency limit does not see these, because a reset stream is closed. More than 20 ends the connection with ENHANCE_YOUR_CALM.
2. **Streams h2 resets because the peer broke a rule** ([`streams.rs`][h2-internal]). Each needs an outgoing RST_STREAM, so a peer that does not read makes the queue grow. Refused streams [count too][h2-refused], since 0.4.20.
3. **Closed streams kept in memory** ([`recv.rs`][h2-expire]) so that late frames can be told from protocol errors. The oldest is evicted at the limit.
4. **DATA frames that carry little or nothing** ([`counts.rs`][h2-counts]). A frame under 256 bytes spends the difference from a budget and a larger one refills it. The first tuning killed healthy connections, and [three releases in one week][h2-cl-0417] adjusted it, and 0.4.21 did so again.

### Advisories and the change each caused

| Advisory                                         | What went wrong                                                | What changed                                                      |
| ------------------------------------------------ | -------------------------------------------------------------- | ----------------------------------------------------------------- |
| [RUSTSEC-2017-0002][rs-17-0002] (CVE-2017-18587) | newlines written into outgoing header values                   | replaced by spaces at first; today `HeaderValue` cannot hold them |
| [RUSTSEC-2020-0008][rs-20-0008] (CVE-2020-35863) | `GET` with a body of unknown length sent without framing       | unknown bodies on `GET`, `HEAD`, `CONNECT` are omitted            |
| [RUSTSEC-2021-0020][rs-0020] (CVE-2021-21299)    | several `Transfer-Encoding` lines read as chunked when illegal | the last coding of the last line decides, else 400                |
| [RUSTSEC-2021-0078][rs-0078] (CVE-2021-32715)    | `Content-Length: +5` accepted                                  | `from_digits`                                                     |
| [RUSTSEC-2021-0079][rs-0079] (CVE-2021-32714)    | chunk size wrapped around                                      | checked arithmetic in the size state                              |
| [RUSTSEC-2022-0022][rs-22-0022]                  | uninitialised header array exposed as initialised              | `MaybeUninit` API in httparse                                     |
| [RUSTSEC-2019-0033][rs-19-0033] (CVE-2019-25008) | `HeaderMap::reserve` overflow, then endless probing            | checked capacity in `http`                                        |
| [RUSTSEC-2023-0034][rs-23-0034] (CVE-2023-26964) | HEADERS then RST_STREAM filled the accept queue                | counter 1 above                                                   |
| [RUSTSEC-2024-0003][rs-24-0003]                  | protocol errors queued unlimited resets                        | counter 2 above                                                   |
| [RUSTSEC-2024-0332][rs-24-0332]                  | CONTINUATION frames decoded without limit                      | [frame count derived from the header limit][h2-cont]              |
| [RUSTSEC-2026-0258][rs-26-0258]                  | unlimited empty DATA frames                                    | counter 4 above                                                   |

There is no advisory for httparse, hyper-util or reqwest in the database at the reviewed revision.

The CONTINUATION fix is a good pattern: "We settled on calculating how many CONTINUATION frames would be needed for a legitimate message to send up to the max header list size. We also add a little bit of padding to that number" ([blog][blog-cont]). The limit follows from one the user already set, so there is nothing new to configure. In code it is the quotient plus a quarter, and never below five.

[1.11.0][hy-cl-1110] made the server drop a `Content-Length` next to `Transfer-Encoding` in either order, and [1.13.0][hy-cl-1130] did the same for the client.

---

## Performance techniques

- **`HeaderMap` as a robin-hood table with a danger level** ([`map.rs`][ht-struct]). Indices are 4 bytes, a 16-bit slot and 15 bits of hash, pointing into a dense entry vector. It starts green, with FNV-1a. An insert that probes 512 slots or displaces 128 entries turns it [yellow][ht-yellow]. On the next insert a yellow table either [grows][ht-reserve], if it was reasonably full, or, if its load is under 20 %, concludes that the collisions are deliberate and rehashes with a keyed hash. Honest traffic never pays for a keyed hash.
- **Standard names are an enum.** Known header names need no allocation and compare as integers ([`name.rs`][ht-name]).
- **A header map is recycled** between exchanges on one connection ([`cached_headers`][conn-state]).
- **SIMD only where it pays.** httparse vectorises the URI and header values and [leaves names to a byte table][hp-simd], since names are short. Dispatch is one cached atomic load. One comment records a real lesson: advance the pointer by a constant before testing, because advancing by the result ["makes each load wait for the previous compare to finish"][hp-sse].
- **Constant start line.** `HTTP/1.1 200 OK` is [written as one literal][role-200], and the `Date` value is cached per thread and [refreshed once a second][role-date].
- **`pipeline_flush`** delays the flush while the read buffer still holds data, to answer a [pipelined](./concepts.md#persistent-connections-and-pipelining) batch in one write. It is off by default.
- **Progress before locks.** h2 [pushes socket writes along][h2-nolock] before taking the stream lock, so that a slow write does not block user threads.

hyper's repository benchmarks were not run for this page. See [benchmarks](./benchmarks.md) for measurements.

---

## Lessons for `sparkles:http`

1. **Split the codec from the I/O schedule.** hyper's traits promised completion I/O and never delivered it, because the state machine decides what to write inside a poll. A core that emits owned segments and learns later that they were sent fits `event-horizon` directly. With one caveat: after a segment is handed to `send` it is final, even if the stream is then reset.
2. **Copy the framing tables, not the parser.** The two body-length columns above are the distilled result of three CVEs. They belong in the specification as test vectors. Go stricter in two places: refuse a bare LF in heads and refuse repeated `chunked`.
3. **Derive secondary limits from primary ones.** The CONTINUATION, reset-memory and small-frame limits all follow from the header, stream and window limits. This keeps the public configuration small.
4. **Never leave a codec default unbounded.** h2's 16 MiB header list was safe under hyper and an outage under Pingora. A sans-I/O package must ship the strict value itself.
5. **Use intrusive queues over a fixed slab.** The stream store with a generation check and per-queue link fields needs no allocation after setup. With fibers pinned to their loop, both of h2's mutexes disappear.
6. **Reserve flow-control window only against bytes in hand,** and account for every discarded DATA byte at the connection level. Write the three 0.4.14 leaks as deterministic tests over `SimNet`.
7. **Make "never sent" a type.** The request comes back to the caller by value if no byte was written. With owned buffers that is natural: `send` returns the buffer. Only this case is safe to retry for every method.
8. **Give the connect its own scope.** The dial must outlive the request that asked for it but not the pool. Hand returned connections to the oldest waiter, and reuse the most recently returned one first.
9. **Take timers from the capability row.** hyper's silent loss of the header timeout without a timer cannot happen if the clock is a required capability.
10. **Decide early what a retained header pins.** Slicing the read buffer is free until a handler stores one header for an hour. A bounded design should either copy on retention or make the lifetime visible with `scope`.

---

## Strengths

- Complete separation from runtime, TLS and policy, with one engine serving Tokio, other executors and a C API.
- Strict framing, with every relaxation opt-in and named.
- Head parsing that copies nothing and neither re-parses nor scans quadratically on slow input.
- An HTTP/2 implementation whose limits are layered, documented and mostly derived.
- Errors that say whether a request was started.

## Weaknesses

- The poll-based boundary shuts out completion runtimes except through a copy.
- Bare LF is accepted in heads, and no option refuses it.
- No limit on total connections or on requests waiting for one in the legacy pool, and no replacement that is stable.
- No stream priority, and round robin by frame only.
- Locks and refcounts on every HTTP/2 path, needed for cross-thread handles even when there is one thread.
- Defaults that depend on something else being configured: the header timeout needs a timer, idle expiry needs a pool timer.

## Key design decisions and trade-offs

| Decision                                         | Rationale                                                                  | Trade-off                                                                |
| ------------------------------------------------ | -------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| Connection-level API only in 1.0                 | the high-level client and server could not be frozen without regrets       | every user needs hyper-util or reqwest; the pool is unstable or "legacy" |
| Own `Read`/`Write` traits                        | independence from Tokio, room for completion I/O                           | an adapter for every runtime; the completion part never arrived          |
| Stateless head parser plus terminator scan       | simple parser, no resumable state to get wrong                             | one extra pass over slow heads                                           |
| Header values as slices of the read buffer       | no copy, no re-validation                                                  | one kept value pins the buffer                                           |
| Strict request framing, lenient response framing | a server must not be smuggled through, a client must work with old servers | two tables to maintain                                                   |
| One-slot body channel with demand                | bounded memory and lazy `100 Continue`                                     | one wake-up per chunk                                                    |
| Retry only what was never written                | safe for every method                                                      | a stale-connection race on `GET` surfaces as an error                    |
| Race checkout against connect, keep the loser    | lowest latency for the waiting request                                     | extra connections under bursts                                           |
| Fixed windows by default, probing optional       | predictable memory                                                         | throughput limited on long fat links until enabled                       |
| Several specific abuse counters in h2            | each matches a real attack                                                 | false positives when tuned wrong, as in August 2026                      |

---

## Sources

- hyper source at `600df4ee`: [`io.rs`][io-init], [`decode.rs`][dec-states], [`role.rs`][role], [`conn.rs`][conn-state], [`dispatch.rs`][disp-struct], [`rt/io.rs`][rt-io]
- hyper [`VISION.md`][vision], [`ROADMAP-1.0.md`][roadmap1] and [`CHANGELOG.md`][hy-cl]
- h2 source at `39a3c7c3` and its [`CHANGELOG.md`][h2-cl]
- httparse source at `d84af962`; http source at `a80bfdaa`; hyper-util source at `e391fbb9`; reqwest source at `eb60d768`
- [RustSec advisory database][rs-root] at `3231c623`
- Sean McArthur, [hyper and the HTTP/2 CONTINUATION flood][blog-cont], April 3, 2024
- Sean McArthur, [composable connection pools in hyper-util][blog-pools], December 3, 2025
- [monoio-compat README][mo-readme] and [monoio-http][mh-dec]
- [RFC 9112][rfc-63], [RFC 9110][rfc-922], [RFC 9113][rfc-692], [RFC 7541][rfc-7541-6]

<!-- References -->

[hyperium/hyper]: https://github.com/hyperium/hyper
[hyperium/h2]: https://github.com/hyperium/h2
[seanmonstar/httparse]: https://github.com/seanmonstar/httparse
[hyperium/hyper-util]: https://github.com/hyperium/hyper-util
[hyperium/http]: https://github.com/hyperium/http
[seanmonstar/reqwest]: https://github.com/seanmonstar/reqwest
[vision]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/docs/VISION.md
[vision-charter]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/docs/VISION.md?plain=1#L11
[vision-io]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/docs/VISION.md?plain=1#L89
[roadmap1]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/docs/ROADMAP-1.0.md
[roadmap1-problems]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/docs/ROADMAP-1.0.md?plain=1#L21-L45
[roadmap1-split]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/docs/ROADMAP-1.0.md?plain=1#L157-L183
[hy-cl]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/CHANGELOG.md
[hy-cl-1131]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/CHANGELOG.md?plain=1#L1
[hy-cl-1130]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/CHANGELOG.md?plain=1#L12
[hy-cl-1110]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/CHANGELOG.md?plain=1#L68
[hy-cl-110]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/CHANGELOG.md?plain=1#L351
[rt-io]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/rt/io.rs#L7-L23
[rt-read]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/rt/io.rs#L84-L88
[rt-write]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/rt/io.rs#L94-L146
[disp-struct]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/dispatch.rs#L22-L29
[disp-loop]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/dispatch.rs#L185-L242
[disp-cancel]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/dispatch.rs#L728-L768
[conn-state]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/conn.rs#L951-L1017
[conn-tka]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/conn.rs#L1112-L1130
[conn-preface]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/conn.rs#L848
[conn-100]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/conn.rs#L410-L425
[conn-drain]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/conn.rs#L888-L904
[conn-dka]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/conn.rs#L915-L921
[role]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs
[role-max]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L31-L34
[role-fast]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L97-L118
[role-uninit]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L158-L172
[role-headers]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L233-L388
[role-te10]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L280-L283
[role-cl]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L297-L312
[role-te-final]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L354-L357
[role-tecl]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L359-L361
[role-200]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L431-L435
[role-date]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L996-L1003
[role-case]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L601-L670
[role-cli-len]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L1298-L1360
[role-setlen]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L1361-L1496
[hdr-digits]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/headers.rs#L101-L126
[hdr-chunked]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/headers.rs#L149-L168
[body-len]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/body/length.rs
[chan]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/body/chan.rs#L48-L76
[dec-limit]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L17-L25
[dec-states]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L70-L84
[dec-overflow]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L268-L278
[dec-ext]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L430-L460
[dec-ext-quote]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L436-L441
[dec-trailer-todo]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L653
[enc-chain]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/encode.rs
[enc-end]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/encode.rs#L222-L241
[enc-trailers]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/encode.rs#L272-L288
[io-init]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/io.rs#L15-L30
[io-max]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/io.rs#L18-L23
[io-list]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/io.rs#L30
[io-strategy]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/io.rs#L543-L616
[io-adaptive]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/io.rs#L387-L458
[hy-hrt]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/server/conn/http1.rs#L361-L373
[hy-time]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/common/time.rs#L73-L89
[h2c-defaults]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/client.rs#L45-L104
[h2s-defaults]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/server.rs#L30-L80
[hy-h2-pipe]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/mod.rs#L194-L238
[hy-ping]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/ping.rs
[hy-ping-doc]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/ping.rs#L10-L20
[hy-bdp]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/ping.rs#L364
[hp-push]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L9-L16
[hp-uninit]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L523
[hp-warn]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L552-L554
[hp-newline]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/macros.rs#L55-L67
[hp-hdr-lf]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L1155-L1184
[hp-config]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L211-L217
[hp-simd]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/runtime.rs#L33-L35
[hp-sse]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/sse42.rs#L12-L14
[h2-cl]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/CHANGELOG.md
[h2-cl-0417]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/CHANGELOG.md?plain=1#L25
[h2-cl-0414]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/CHANGELOG.md?plain=1#L60
[h2-const]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/mod.rs#L33-L47
[h2-store]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/store.rs#L23-L35
[h2-queue]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/store.rs#L37-L59
[h2-stream]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/stream.rs#L20-L129
[h2-buffer]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/buffer.rs
[h2-locks]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/streams.rs#L25-L35
[h2-refused]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/streams.rs#L168-L179
[h2-nolock]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/streams.rs#L189-L199
[h2-internal]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/streams.rs#L1752-L1791
[h2-pop]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/prioritize.rs#L701-L903
[h2-prio-todo]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/prioritize.rs#L456
[h2-reclaim]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/prioritize.rs#L579-L665
[h2-flow]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/flow_control.rs#L18-L108
[h2-ignore]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/recv.rs#L849-L863
[h2-recvreset]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/recv.rs#L961-L998
[h2-expire]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/recv.rs#L1098-L1118
[h2-counts]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/streams/counts.rs#L120-L138
[h2-budget]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/connection.rs#L98-L114
[h2-resetmax]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/connection.rs#L151-L158
[h2-graceful]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/connection.rs#L689-L711
[h2-ping]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/ping_pong.rs#L97-L135
[h2-16m]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_read.rs#L22
[h2-cont]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_read.rs#L115-L122
[h2-fw-buf]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_write.rs#L63-L77
[h2-hp-dec]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/decoder.rs#L140-L163
[h2-hp-never]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/decoder.rs#L240
[h2-hp-cap]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/encoder.rs#L7
[h2-hp-str]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/encoder.rs#L256-L301
[h2-hp-table]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/table.rs#L13-L46
[h2-hp-skip]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/table.rs#L138-L155
[h2-hp-huff]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/hpack/huffman/decode.rs#L1-L39
[ht-struct]: https://github.com/hyperium/http/blob/a80bfdaaf93cb9b37d6cc56272314ac31ae19754/src/header/map.rs#L43-L118
[ht-max]: https://github.com/hyperium/http/blob/a80bfdaaf93cb9b37d6cc56272314ac31ae19754/src/header/map.rs#L51-L60
[ht-yellow]: https://github.com/hyperium/http/blob/a80bfdaaf93cb9b37d6cc56272314ac31ae19754/src/header/map.rs#L363-L394
[ht-reserve]: https://github.com/hyperium/http/blob/a80bfdaaf93cb9b37d6cc56272314ac31ae19754/src/header/map.rs#L1899-L1940
[ht-name]: https://github.com/hyperium/http/blob/a80bfdaaf93cb9b37d6cc56272314ac31ae19754/src/header/name.rs#L43-L47
[hu-auto]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/server/conn/auto/mod.rs
[hu-graceful]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/server/graceful.rs#L20-L78
[hu-legacy]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/mod.rs#L13
[hu-key]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L98
[hu-retry]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L254-L277
[hu-h1ready]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L363-L369
[hu-race]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L397-L486
[hu-defaults]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L1033-L1055
[hu-timer]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L1057
[hu-inner]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/pool.rs#L77-L102
[hu-connlock]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/pool.rs#L173-L199
[hu-pop]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/pool.rs#L300-L338
[hu-put]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/pool.rs#L348-L412
[hu-newpool]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/pool/mod.rs#L1-L5
[hu-singleton]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/pool/singleton.rs#L156-L163
[hu-cl-0119]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/CHANGELOG.md?plain=1#L83
[hu-cl-0121]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/CHANGELOG.md?plain=1#L27
[hu-cl-0122]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/CHANGELOG.md?plain=1#L12
[hu-dns]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/dns.rs#L122
[hu-he]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L236
[hu-he2]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L395-L438
[hu-ctimeout]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L996-L1036
[rq-defaults]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/async_impl/client.rs#L303-L420
[rq-vectored]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/connect.rs#L1465-L1467
[rq-alpn]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/connect.rs#L1600
[rq-retry]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/retry.rs#L301-L315
[rq-budget]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/retry.rs#L105-L112
[mo-readme]: https://github.com/bytedance/monoio/blob/8675e9406ea7943c441d969e38c3f5fc198ef6d1/monoio-compat/README.md?plain=1#L41
[mo-safe]: https://github.com/bytedance/monoio/blob/8675e9406ea7943c441d969e38c3f5fc198ef6d1/monoio-compat/src/safe_wrapper.rs#L14-L128
[mh-dec]: https://github.com/monoio-rs/monoio-http/blob/c8f8187dbd434c6a923a7f6b07664d600025735a/monoio-http/src/h1/codec/decoder.rs
[mh-h2]: https://github.com/monoio-rs/monoio-http/blob/c8f8187dbd434c6a923a7f6b07664d600025735a/monoio-http/src/h2/mod.rs
[rs-root]: https://github.com/rustsec/advisory-db
[rs-17-0002]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/hyper/RUSTSEC-2017-0002.md
[rs-20-0008]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/hyper/RUSTSEC-2020-0008.md
[rs-0020]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/hyper/RUSTSEC-2021-0020.md
[rs-0078]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/hyper/RUSTSEC-2021-0078.md
[rs-0079]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/hyper/RUSTSEC-2021-0079.md
[rs-22-0022]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/hyper/RUSTSEC-2022-0022.md
[rs-19-0033]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/http/RUSTSEC-2019-0033.md
[rs-23-0034]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/h2/RUSTSEC-2023-0034.md
[rs-24-0003]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/h2/RUSTSEC-2024-0003.md
[rs-24-0332]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/h2/RUSTSEC-2024-0332.md
[rs-26-0258]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/h2/RUSTSEC-2026-0258.md
[rs-26-0389]: https://github.com/rustsec/advisory-db/blob/3231c6234257742c4c9db43aa07cf9eaad7f9279/crates/pingora-core/RUSTSEC-2026-0389.md
[blog-cont]: https://seanmonstar.com/blog/hyper-http2-continuation-flood/
[blog-pools]: https://seanmonstar.com/blog/hyper-util-composable-pools/
[rfc-63]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[rfc-922]: https://www.rfc-editor.org/rfc/rfc9110#section-9.2.2
[rfc-692]: https://www.rfc-editor.org/rfc/rfc9113#section-6.9.2
[rfc-7541-6]: https://www.rfc-editor.org/rfc/rfc7541#section-6.2.3
