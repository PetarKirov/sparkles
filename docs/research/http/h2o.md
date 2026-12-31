# H2O and picohttpparser (C)

An event-driven HTTP/1, HTTP/2 and HTTP/3 server and library built around one question, "which byte should leave the machine next?", together with the small stateless HTTP/1 parser that many other projects borrowed from it.

| Field               | Value                                                                                     |
| ------------------- | ----------------------------------------------------------------------------------------- |
| Language            | C                                                                                         |
| License             | MIT ([`LICENSE`][license]); picohttpparser: MIT or Perl ([`README.md`][readme-md])        |
| Repository          | [h2o/h2o][repo] · [h2o/picohttpparser][pico-repo]                                         |
| Documentation       | [h2o.examp1e.net][docs] · [Security advisories][adv]                                      |
| Category            | Origin server, reverse proxy, embeddable library (`libh2o`)                               |
| Version studied     | `2.3.0-DEV` ([`version.h#L29`][version-h-l29]), commit `52a347613224` of December 8, 2026 |
| Parser studied      | picohttpparser commit `dd573d8fa926` of October 27, 2026; H2O bundles the same source     |
| Client side studied | `lib/common/httpclient.c` and its HTTP/1 and HTTP/2 back ends, used by the reverse proxy  |
| Pattern             | One event loop per thread, callbacks, pull-based response generators                      |
| Protocol core shape | picohttpparser is sans-I/O; everything above it is coupled to `h2o_socket_t`              |

> The project has published no numbered release since `2.3.0-beta2` ([`Changes`][changes]). Its advisories name fixed commits, not versions, so a deployment is described by a commit of `master`.

---

## Overview

### What it solves

H2O starts from the user's waiting time instead of the server's throughput. An HTTP/2 server that hands a megabyte of image data to the kernel has already decided what the next megabyte on the wire is, and a stylesheet request that arrives a moment later must wait behind it. H2O keeps that decision open as long as it can: a constant-time priority scheduler, a send buffer kept nearly empty when the path is slow, and TLS records small enough to be useful one packet at a time.

picohttpparser solves a narrower problem: turning a contiguous buffer into request-line and header slices without state, copies or allocation.

### Design philosophy

The documentation states the latency rule directly ([`http2_directives.mt#L94-L97`][http2-directives-mt-l94-l97]):

> _"In order to do so, send buffer of the TCP/IP stack should be kept empty except for the packets in-flight, and size of the TLS records must be small enough to avoid head-of-line blocking."_

The parser's README states its contract in one sentence ([`README.md`][readme-md]):

> _"Unlike most parsers, it is stateless and does not allocate memory by itself."_

And the abuse rule is a proportion, not a list of forbidden behaviours ([`connection.c#L337-L352`][connection-c-l337-l352]):

> _"By doing so, we penalize connections that generate resets for >50% of requests."_

---

## How it works

Each worker thread runs one event loop with its own epoll or kqueue instance. A connection owns a socket with one growable input buffer. A request owns an arena. A response is a **generator** with a `proceed` callback: the protocol layer calls it when, and only when, it is able to send more.

```text
socket readable -> read into sock->input (one contiguous buffer)
   HTTP/1: phr_parse_request over the whole buffer, remembering last_len
   HTTP/2: _read_expect(buffer) -> frame handler; needs the whole frame
        -> h2o_process_request -> handler -> h2o_start_response(generator)

socket writable (HTTP/2)
   scheduler picks a stream -> stream copies one DATA frame into conn->_write.buf
        -> buffer big enough or window empty -> one write
        -> write completes -> generator.proceed() for streams that need data
```

A handler that produces data faster than the client reads it is simply not called. This is the same shape as a pull-based body sink in a completion design, and it is the part of H2O that transfers most directly.

---

## Architecture & I/O boundary

- **Readiness loop, own abstraction.** `h2o_socket_t` sits over an internal event loop or libuv. The internal loop selects epoll, kqueue or poll at compile time ([`evloop.c.h#L87-L113`][evloop-c-h-l87-l113]) and caps one read or one write per loop turn at 1 MiB, so one fast peer cannot hold the thread ([`evloop.c.h#L115-L116`][evloop-c-h-l115-l116]).
- **Write now, wait only if needed.** A write is attempted immediately; the loop is asked for writability only for the remainder.
- **The HTTP/1 parser is separate; HTTP/2 is not.** picohttpparser takes a pointer and a length. The HTTP/2 connection object holds a function pointer `_read_expect` that consumes bytes and returns a count or "incomplete" ([`connection.c#L1338-L1432`][connection-c-l1338-l1432]), which is a sans-I/O shape, but the functions behind it write to the socket, link timers and call handlers. See [sans-I/O](./concepts.md#sans-io).
- **Threads share almost nothing.** The exception that matters is the upstream connection pool, which is shared and takes a mutex on every lookup and return ([`socketpool.c#L485-L545`][socketpool-c-l485-l545]).

### Where io_uring is, and is not

H2O does **not** use io_uring for networking. `lib/common/io_uring.c` has one job: splice a file that may not be in the page cache into a pipe without blocking the loop.

| Aspect      | Choice                                                                                                   |
| ----------- | -------------------------------------------------------------------------------------------------------- |
| Operation   | file to pipe `splice`, then an ordinary pipe-to-socket `splice` ([`file.c#L251-L261`][file-c-l251-l261]) |
| Loop bridge | the ring's descriptor is polled by the epoll loop ([`io_uring.c#L208-L222`][io-uring-c-l208-l222])       |
| Submission  | tries to complete synchronously first ([`io_uring.c#L143-L150`][io-uring-c-l143-l150])                   |
| Default     | off, and marked experimental ([`file_directives.mt#L117-L134`][file-directives-mt-l117-l134])            |

The documented reason is the blocking call it replaces:

> _"By default, H2O uses system calls such as pread (2) or sendfile (2), which block if the file being read is not in the page cache."_

Cancellation is instructive. An operation in flight cannot be withdrawn, so the response generator stays alive through a reference count and the request pointer in it is cleared; the completion finds it empty and only releases resources ([`file.c#L145-L174`][file-c-l145-l174]). That is the ownership rule [`sparkles:event-horizon`](./sparkles-baseline.md) applies to every operation.

---

## HTTP/1.1 parsing & framing

### picohttpparser: the contract

```c
// returns number of bytes consumed if successful, -2 if request is partial, -1 if failed
int phr_parse_request(const char *buf, size_t len, const char **method, size_t *method_len,
                      const char **path, size_t *path_len, int *minor_version,
                      struct phr_header *headers, size_t *num_headers, size_t last_len);
```

- **Stateless.** Nothing is kept between calls. On `-2` the caller appends more bytes and calls again from the first byte. Results are slices into the caller's buffer.
- **`last_len` prevents quadratic work.** A client sending one byte at a time would otherwise make the parser re-read the whole head on every byte. When `last_len` is non-zero, the parser first runs `is_complete`, which looks for the blank line starting three bytes before the old end ([`picohttpparser.c#L205-L231`][picohttpparser-c-l205-l231]); without a blank line it returns `-2` at once ([`picohttpparser.c#L423-L427`][picohttpparser-c-l423-l427]). Each byte is therefore scanned a small constant number of times.
- **The caller owns every limit.** The parser has no maximum length. H2O passes at most 417,792 bytes (`H2O_MAX_REQLEN`, 8192 + 4096 × 100, [`header.h#L31-L54`][header-h-l31-l54]) and answers 400 beyond that ([`http1.c#L663-L674`][http1-c-l663-l674]).
- **SIMD is one instruction.** With SSE4.2, `pcmpestri` finds the first byte outside a set of up to eight ranges, 16 bytes at a time ([`picohttpparser.c#L113-L140`][picohttpparser-c-l113-l140]); otherwise an eight-times-unrolled loop scans for non-printable bytes ([`picohttpparser.c#L155-L178`][picohttpparser-c-l155-l178]).

What it accepts beyond RFC 9112, and what it rejects:

| Input                                         | Behaviour                         | Source                                                     |
| --------------------------------------------- | --------------------------------- | ---------------------------------------------------------- |
| Bare LF as line end, bare LF blank line       | accepted                          | [`picohttpparser.c#L180-L203`][picohttpparser-c-l180-l203] |
| One empty line before the request line        | skipped                           | [`picohttpparser.c#L367-L374`][picohttpparser-c-l367-l374] |
| Several spaces between request-line parts     | accepted                          | [`picohttpparser.c#L380-L397`][picohttpparser-c-l380-l397] |
| Folded header line                            | returned as a header with no name | [`picohttpparser.c#L310-L343`][picohttpparser-c-l310-l343] |
| More headers than the array holds             | `-1`, the same as a syntax error  | [`picohttpparser.c#L315-L322`][picohttpparser-c-l315-l322] |
| Space before the colon                        | rejected                          | [`picohttpparser.c#L323-L338`][picohttpparser-c-l323-l338] |
| Status outside 100 to 599                     | rejected                          | [`picohttpparser.c#L241-L250`][picohttpparser-c-l241-l250] |
| `Host`, `Content-Length`, `Transfer-Encoding` | not looked at                     | caller's job                                               |

Three consequences for a borrower. Whoever calls the parser must reject nameless headers, must implement all [message framing](./concepts.md#message-framing) rules, and cannot tell "431, too many headers" from "400, malformed".

### The chunked decoder

`phr_decode_chunked` is the stateful part. It removes chunk framing **in place** by moving payload bytes towards the front of the buffer, so it needs a writable buffer it does not share.

- Chunk size: at most 16 hex digits, and only white space, `;` or CR may follow ([`picohttpparser.c#L563-L593`][picohttpparser-c-l563-l593]). LF inside an extension and a missing CR after data are errors ([`picohttpparser.c#L594-L655`][picohttpparser-c-l594-l655]).
- Trailers are skipped, not parsed, and a bare LF still ends a trailer line ([`picohttpparser.c#L662-L687`][picohttpparser-c-l662-l687]).
- Framing overhead is bounded: once overhead reaches 100 KB it may not exceed about three quarters of what was read ([`picohttpparser.c#L695-L706`][picohttpparser-c-l695-l706]). This is the one resource limit in the library, and the counterpart of nginx's [chunked ratio check](./nginx.md#limits-hardening).

### H2O's own framing rules

Server side:

- a folded header is rejected; names are lower-cased in place and the original spelling is kept for forwarding;
- `Transfer-Encoding` must be exactly `chunked`; anything else is 400 ([`http1.c#L347-L357`][http1-c-l347-l357]).

The client's rules were tightened after an advisory ([GHSA-cg3c-j8q5-285m][adv-cg3c], December 8, 2026). The response parser now rejects a repeated `Transfer-Encoding`, rejects conflicting or invalid lengths, collapses identical ones, and never reuses a connection that carried both fields ([`http1client.c#L459-L531`][http1client-c-l459-l531]). `Transfer-Encoding` on HTTP/1.0 and framing fields on a 204 also disable reuse ([`http1client.c#L572-L594`][http1client-c-l572-l594]).

The client keeps one deliberate leniency: a peer that closes after a complete chunk but without the final `0` chunk is treated as success, because "browsers appear to ignore a missing `0\r\n` chunk" ([`http1client.c#L322-L334`][http1client-c-l322-l334]).

---

## HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

### Framing

A frame is handled only once it is completely in the input buffer, which is safe because H2O never raises `SETTINGS_MAX_FRAME_SIZE` above 16,384 ([`http2.h#L32-L39`][http2-h-l32-l39]). `CONTINUATION` payloads are collected in a separate buffer capped at `H2O_MAX_REQLEN` ([`connection.c#L782-L828`][connection-c-l782-l828]). The client side had no such cap until December 2026 ([GHSA-vfx2-6xv6-jrrq][adv-vfx2]); it now closes the connection with `ENHANCE_YOUR_CALM`, because the [HPACK](./concepts.md#hpack) state cannot be kept in step without decoding the block ([`http2client.c#L487-L492`][http2client-c-l487-l492]).

### HPACK

- **Validation is part of Huffman decoding.** The decoder walks a table four bits at a time, and each entry carries flags saying which character classes the decoded byte violates ([`hpack.c#L85-L161`][hpack-c-l85-l161]). Checking a header value costs no second pass.
- **Two severities.** An invalid character is a _soft_ error: decoding continues so the table stays in step, and the request gets 400. A broken block is a hard error that ends the connection ([`hpack.c#L441-L454`][hpack-c-l441-l454]). The soft flags are stored with the dynamic-table entry, so an indexed reference to a bad header is still bad.
- **Names are interned.** A known name decodes to a pointer into a static token table, so later comparisons are pointer comparisons. Dynamic-table values are reference-counted and shared with request arenas instead of copied. This matters for memory amplification: a one-byte index does not allocate a copy of the value.
- **Two limits on count.** More than 100 fields is a soft error; more than 1000 closes the connection ([`hpack.h#L30-L36`][hpack-h-l30-l36], [`hpack.c#L546-L553`][hpack-c-l546-l553]). Decoded name and value bytes are bounded by `H2O_MAX_REQLEN`. The advisory for an HPACK decompression attack ([CVE-2026-54340][adv-qcrr]) names both parts of the problem: amplified state, and stalled streams that keep it alive.
- **The encoder bounds its own search.** Its dynamic table is capped at 32 entries so that a linear scan stays cheap ([`hpack.c#L949-L954`][hpack-c-l949-l954]). Values under 20 bytes of fields marked `dont_compress` are sent as literals, bypassing Huffman coding; with an indexed name they are also marked never-indexed ([`hpack.c#L925-L948`][hpack-c-l925-l948]).

### Flow control

| Window              | Value                                         | Refill rule                                                                                 |
| ------------------- | --------------------------------------------- | ------------------------------------------------------------------------------------------- |
| Server, connection  | 16 MiB ([`http2.h#L32-L39`][http2-h-l32-l39]) | at half, regardless of consumption ([`connection.c#L1009-L1013`][connection-c-l1009-l1013]) |
| Server, stream      | 65,535 initially                              | by consumption, batched ([`connection.c#L838-L845`][connection-c-l838-l845])                |
| Server, active body | 16 MiB ([`h2o.h#L70-L73`][h2o-h-l70-l73])     | raised only when a handler reads the body                                                   |
| Client, connection  | 16 MiB                                        | when under half ([`http2client.c#L124-L134`][http2client-c-l124-l134])                      |
| Client, stream      | `max_buffer_size`                             | by free buffer space ([`http2client.c#L1415-L1422`][http2client-c-l1415-l1422])             |

The server limits memory by counting bodies: only **one** request body per connection is streamed at a time by default ([`config.c#L197-L205`][config-c-l197-l205]). Because the connection window is refilled without regard to consumption, that count and the small initial stream window are what actually bounds memory. See [flow control](./concepts.md#flow-control).

The client's default is the opposite: `max_buffer_size` is `SIZE_MAX` ([`proxy.c#L764-L771`][proxy-c-l764-l771]), which becomes an advertised stream window of `INT32_MAX` ([`http2client.c#L153-L159`][http2client-c-l153-l159]). Deployments set it.

### Scheduling

The scheduler is the best-known part of H2O, and it is small ([`scheduler.c`][scheduler-c]).

- Each node of the RFC 7540 dependency tree owns a queue of **64 linked lists and one 64-bit bitmap**. The next list to serve is a count-leading-zeros on the bitmap, so choosing a stream costs the same with one stream or a hundred ([`scheduler.c#L26-L31`][scheduler-c-l26-l31], [`scheduler.c#L48-L125`][scheduler-c-l48-l125]).
- Weighted sharing uses a table of distances: after sending, a stream is re-queued further away the lower its weight, and the fractional remainder is carried as a per-node deficit, which is deficit round robin.
- An internal weight of 257 means "send before everything else".
- A connection is assumed to use Chromium's style of dependency tree until its frames show otherwise; on such a connection a `priority` response header can move a stream ([`stream.c#L250-L282`][stream-c-l250-l282]).

Nothing here implements RFC 9218 signalling for HTTP/2, and the server does not send `SETTINGS_NO_RFC7540_PRIORITIES` ([`connection.c#L65-L75`][connection-c-l65-l75]). The bitmap queue is useful either way: RFC 9218's eight urgency levels need one byte of bitmap. See [stream priority](./concepts.md#stream-priority).

### Late binding of data

The scheduler only helps if the decision is taken late:

1. One write is in flight at a time; new frames collect in a second buffer ([`connection.c#L1652-L1683`][connection-c-l1652-l1683]).
2. When a write completes, the connection does not immediately write again. It asks to be told when the socket is writable, and only then picks streams ([`connection.c#L1602-L1608`][connection-c-l1602-l1608]).
3. The amount taken is limited to what the kernel can send now, computed from the congestion window (next section).

---

## TLS & ALPN

TLS 1.3 uses picotls and TLS 1.2 uses OpenSSL, on the same port. The server feeds the ClientHello to picotls without consuming the input; if picotls answers `PROTOCOL_VERSION`, the same bytes go to OpenSSL ([`socket.c#L2009-L2041`][socket-c-l2009-l2041]).

- **[ALPN](./concepts.md#alpn)**: the server prefers `h2`, still accepts the draft names `h2-16` and `h2-14`, then `http/1.1` ([`util.c#L932-L943`][util-c-l932-l943]). The client offers `h2` and `http/1.1` when it wants HTTP/2 and offers **no ALPN at all** when it has chosen HTTP/1 ([`httpclient.c#L239-L268`][httpclient-c-l239-l268]).
- **Hostname verification** was skipped for upstream TLS 1.3 connections until October 2026: the certificate chain was checked but not the name ([CVE-2026-149008][adv-67m7]). The check lived on the TLS 1.2 path only. It now runs when the client handshake completes. The advisory is a strong argument for one completion function through which every handshake must pass.
- **Client session cache**: 4096 entries for 24 hours ([`h2o.h#L88-L97`][h2o-h-l88-l97]), keyed by server name and port ([`socket.c#L2127-L2140`][socket-c-l2127-l2140]).
- **Server sessions** were not bound to address, port or certificate, which let an attacker replay a resumption against another listener of the same process ([CVE-2023-41337][adv-5v5r]).
- **0-RTT**: a request received in early data may be answered 425 by the origin, and H2O replays it once the handshake is complete ([`connection.c#L1445-L1463`][connection-c-l1445-l1463]). See [replay and retry](./concepts.md#replay-and-retry).

### Record sizing

Two mechanisms, with different conditions:

| Condition                                                                              | Record payload                     | Source                                     |
| -------------------------------------------------------------------------------------- | ---------------------------------- | ------------------------------------------ |
| RTT at least 50 ms, loop time at most 10% of RTT, congestion window under 65,535 bytes | one TCP segment minus TLS overhead | [`socket.c#L652-L716`][socket-c-l652-l716] |
| Not measured or not eligible, first 64 KiB on the connection                           | 1400 bytes minus TLS overhead      | [`socket.c#L805-L825`][socket-c-l805-l825] |
| Otherwise                                                                              | full 16 KiB records                | same                                       |

In the first case the socket also gets `TCP_NOTSENT_LOWAT` set to 1 ("cannot be set to zero on Linux"), and the suggested write size is the free congestion window, read from `TCP_INFO`, times the record payload ([`socket.c#L718-L758`][socket-c-l718-l758]). Defaults are in [`config.c#L197-L205`][config-c-l197-l205].

### Kernel TLS

kTLS is transmit-only, TLS 1.3 with AES-GCM only, off by default (`h2o_socket_use_ktls = 0`, [`socket.c#L204`][socket-c-l204]) and used only when the source can be sent with a `sendfile`-style call. Even then the switch waits until 65,536 bytes have been written, so that the small records of the start-up phase are still produced in user space ([`evloop.c.h#L481-L558`][evloop-c-h-l481-l558]). Under kTLS H2O does not send `close_notify`; this is marked as a TODO ([`socket.c#L545-L560`][socket-c-l545-l560]).

---

## Connection lifecycle

### Upstream pool

One pool object holds idle HTTP/1 sockets for a set of targets.

- **Key**: scheme, host and port for the global pool ([`socketpool.c#L448-L463`][socketpool-c-l448-l463]); a configured pool with its own TLS context otherwise.
- **Liveness**: before reuse, `recv(MSG_PEEK)` of one byte. Only `EAGAIN` means usable; end-of-stream and _unexpected data_ both discard the socket ([`socketpool.c#L513-L543`][socketpool-c-l513-l543]).
- **Order**: oldest first. **Idle time**: 2000 ms ([`socketpool.c#L132-L149`][socketpool-c-l132-l149]). There is no working capacity limit; the code says "FIXME respect `capacity`" ([`socketpool.c#L335-L337`][socketpool-c-l335-l337]).
- **HTTP/2 connections** live in a per-thread list instead, sorted by the fraction of streams in use ([`http2client.c#L169-L200`][http2client-c-l169-l200]). `GOAWAY` removes the connection from the list and fails streams above the last id with a distinct "refused" error ([`http2client.c#L818-L839`][http2client-c-l818-l839]).

**When may a connection go back to the pool?** Until December 2026 this was decided when the response headers arrived. An error later in the body did not clear the decision, so a connection with an unfinished response could be pooled and its remaining bytes read as the answer to the next request ([GHSA-94mq-frrj-r7x5][adv-94mq]). The fix clears the flag on every error path ([`http1client.c#L154-L173`][http1client-c-l154-l173]). The flag is also cleared for:

- bytes left over after the message ([`http1client.c#L225-L232`][http1client-c-l225-l232], [`http1client.c#L606-L612`][http1client-c-l606-l612]);
- a body delimited by close; a `Connection` field without `keep-alive`; HTTP/1.0;
- a rejected `CONNECT`, because tunnel bytes may have been sent optimistically ([`http1client.c#L595-L600`][http1client-c-l595-l600], [GHSA-vp77-fwxc-6qjj][adv-vp77]).

The flag starts permissive and is cleared in many places. A design in which reuse is granted at exactly one point, "message complete, nothing left over, request fully sent", would not have had the bug.

### DNS and address selection

Resolution is `getaddrinfo` on helper threads, **one thread by default** ([`hostinfo.c#L51`][hostinfo-c-l51]), so one slow name delays all others. The proxy then picks one of the returned addresses ([`socketpool.c#L444-L445`][socketpool-c-l444-l445]) and does not race them.

Only the forward-proxy `CONNECT` handler has [Happy Eyeballs](./concepts.md#happy-eyeballs) timers: 50 ms resolution delay and 250 ms attempt delay ([`h2o.h#L88-L97`][h2o-h-l88-l97]). It differs from RFC 8305 in one important way: when the attempt timer fires it **closes** the running attempt and starts the next ([`connect.c#L397-L409`][connect-c-l397-l409]). A host whose connect takes 300 ms fails on every address except the last. The simple timer also had a bug: an attempt that failed before the timer expired left it linked, and linking it again aborted the process ([GHSA-x544-mhr3-x6pm][adv-x544]). A structured-concurrency race, with the timer scoped to the attempt, has no such state.

### Timeouts

| Timer                              | Default   | Source                                             |
| ---------------------------------- | --------- | -------------------------------------------------- |
| TLS handshake                      | 10 s      | [`h2o.h#L70-L87`][h2o-h-l70-l87]                   |
| HTTP/1 whole request head and idle | 10 s      | same                                               |
| HTTP/1 between reads of a request  | 5 s       | same                                               |
| HTTP/2 idle                        | 10 s      | same                                               |
| HTTP/2 write stalled               | 60 s      | [`http2_common.h#L79-L81`][http2-common-h-l79-l81] |
| Graceful shutdown                  | none      | [`h2o.h#L70-L87`][h2o-h-l70-l87]                   |
| Upstream connect, first byte, I/O  | 30 s each | [`config.c#L189-L191`][config-c-l189-l191]         |
| Upstream idle                      | 2 s       | [`socketpool.c#L132-L149`][socketpool-c-l132-l149] |

The two HTTP/1 request timers run together ([`http1.c#L854-L861`][http1-c-l854-l861]): the total defeats a slow drip, the I/O timer detects a dead peer early. On timeout the connection is closed without a 408 ([`http1.c#L827-L838`][http1-c-l827-l838]).

### Retries

The proxy never resends a request after it has been dispatched. If the upstream _refused_ the stream (`REFUSED_STREAM`, or an id above the `GOAWAY` limit) it passes that fact on: an HTTP/2 client receives `REFUSED_STREAM`, and an HTTP/1 client has its connection closed without a byte, so that it may retry ([`proxy.c#L594-L610`][proxy-c-l594-l610], [`http1.c#L1093-L1097`][http1-c-l1093-l1097]). Any other failure is a 502. Connect failures move on to the next target, each at most once ([`socketpool.c#L369-L392`][socketpool-c-l369-l392]).

### Graceful shutdown

HTTP/2 shutdown takes two steps: a `GOAWAY` with the maximum stream id, then, a second later, one with the real last id ([`connection.c#L77-L128`][connection-c-l77-l128]). Requests already on the wire are therefore served instead of refused, which is the sequence [RFC 9113 section 6.8][rfc9113-6.8] recommends. For HTTP/1 there is no lingering close; the source has "TODO use lingering close" ([`http1.c#L150-L156`][http1-c-l150-l156]), so an early error response to a large upload can be lost to a TCP reset. Compare nginx's [connection lifecycle](./nginx.md#connection-lifecycle) and see [graceful shutdown](./concepts.md#graceful-shutdown).

---

## Memory, buffers & backpressure

- **Arena per request.** Chunks of 4096 bytes come from a thread-local free list; a request for about a quarter of a chunk or more is allocated separately ([`memory.c#L191-L222`][memory-c-l191-l222]). Reference-counted objects can be linked to an arena and are released with it ([`memory.c#L224-L246`][memory-c-l224-l246]).
- **Free lists shrink by low-water mark.** Periodically, half of the buffers that were never needed since the last pass are released ([`memory.c#L129-L153`][memory-c-l129-l153]). It needs one integer and adapts to load without a tuning knob.
- **One contiguous input buffer** that doubles when full, starting near 8 KiB ([`socket.c#L184-L190`][socket-c-l184-l190]). At 32 MiB it moves to a memory-mapped temporary file ([`memory.c#L437-L486`][memory-c-l437-l486]). Contiguity is what makes the stateless parser possible, and it costs a copy on growth. Slices handed out earlier break when the buffer moves, so header values must be copied out when a body follows ([`http1.c#L477-L493`][http1-c-l477-l493]).
- **[Backpressure](./concepts.md#backpressure)** on responses is the pull model. On requests, HTTP/1 stops reading after each fragment until the handler asks for more. For HTTP/2, control-frame replies are bounded too: when 512 KiB of output is waiting, H2O stops reading from the socket ([`connection.c#L1516-L1523`][connection-c-l1516-l1523], [`http2_common.h#L79-L81`][http2-common-h-l79-l81]), which answers `PING` and `SETTINGS` floods without a counter.
- **Small stacks.** Stack buffers sized by request data overflowed small worker stacks ([GHSA-hv3m-rj3x-c3qw][adv-hv3m]). Fiber stacks are in the same position.

---

## Limits & hardening

| Limit                                      | Default       | On violation                      | Source                                                 |
| ------------------------------------------ | ------------- | --------------------------------- | ------------------------------------------------------ |
| Request head bytes                         | 417,792       | HTTP/1: 400; HTTP/2: stream reset | [`header.h#L31-L54`][header-h-l31-l54]                 |
| Header fields                              | 100           | 400                               | same                                                   |
| HPACK fields, hard                         | 1000          | connection error                  | [`hpack.h#L30-L36`][hpack-h-l30-l36]                   |
| Request body                               | 1 GiB         | HTTP/1: 413; HTTP/2: stream reset | [`h2o.h#L70-L87`][h2o-h-l70-l87]                       |
| Connections per process                    | 1024          | stop accepting                    | [`main.c#L350-L360`][main-c-l350-l360]                 |
| HTTP/2 streams advertised                  | 100           | `REFUSED_STREAM`                  | [`http2.h#L32-L39`][http2-h-l32-l39]                   |
| Requests processed at once, per connection | 100           | queued                            | [`config.c#L197-L205`][config-c-l197-l205]             |
| Streaming bodies per connection            | 1             | queued                            | same                                                   |
| Idle streams with priority only            | 16            | `ENHANCE_YOUR_CALM`               | [`connection.c#L1150-L1165`][connection-c-l1150-l1165] |
| Suspicious resets                          | budget of 100 | 100 ms delay before new requests  | [`connection.c#L337-L352`][connection-c-l337-l352]     |
| Output waiting                             | 512 KiB       | stop reading                      | [`http2_common.h#L79-L81`][http2-common-h-l79-l81]     |
| Informational responses from upstream      | 10            | request fails                     | [`httpclient.h#L42`][httpclient-h-l42]                 |

### The reset budget

The answer to Rapid Reset ([CVE-2023-44487][adv-2m7v]) and later to MadeYouReset ([CVE-2025-8671][adv-mrjm]) is a budget that starts at 100. A stream that ends in a reset caused by the peer costs one; any other stream gives one back, up to the cap. "Caused by the peer" covers both an explicit `RST_STREAM` and an invalid frame that forces the server to reset, which is the second attack. At zero, the connection's pending requests wait 100 ms before they are processed ([`connection.c#L205-L235`][connection-c-l205-l235]).

Slowing down instead of closing is a real design difference. A legitimate client that cancels many requests keeps its connection, and an attacker gets at most one batch of work each 100 ms.

### What the 2025 and 2026 advisories teach

| Advisory                        | Defect                                                        | Rule                                                     |
| ------------------------------- | ------------------------------------------------------------- | -------------------------------------------------------- |
| [GHSA-cg3c-j8q5-285m][adv-cg3c] | conflicting response framing forwarded downstream             | validate responses as strictly as requests               |
| [GHSA-94mq-frrj-r7x5][adv-94mq] | reuse decided at headers, not revoked on error                | decide reuse once, at message end                        |
| [GHSA-7vg6-f5pg-mf8h][adv-7vg6] | tunnel bytes sent after an upgrade became an ordinary request | "is a tunnel" must be a state, not a flag on the request |
| [CVE-2026-149008][adv-67m7]     | name check missing on one TLS version's path                  | one exit from the handshake                              |
| [GHSA-c8f9-9f3v-qwmw][adv-c8f9] | a callback freed the object that called it                    | completion ownership must be explicit                    |
| [GHSA-vfx2-6xv6-jrrq][adv-vfx2] | limit present on the server, missing on the client            | one limit table for both roles                           |

GitHub lists 22 H2O advisories published on December 8, 2026 alone ([list][adv]). Several are use-after-free bugs in callback code: the cost of manual lifetime across asynchronous steps.

---

## Performance techniques

- **`MSG_ZEROCOPY` for encrypted output of 4 KiB and more.** TLS output is written with non-temporal stores straight to memory and handed to the kernel without a copy. A comment records that lowering the threshold from 16 KiB to 4 KiB raised throughput "by ~10%" in a synthetic benchmark ([`evloop.c.h#L241-L264`][evloop-c-h-l241-l264]). Buffers come back through the socket's error queue, whose 32-bit counters are widened to 64 bits, and closing the socket waits for them ([`epoll.c.h#L75-L156`][epoll-c-h-l75-l156]).
- **Splice through a pipe for proxied bodies.** Used only when at least 64 KiB remain, the length is known and the upstream is plaintext; the comment reports "clear improvement (5%)" at that margin ([`http1client.c#L629-L636`][http1client-c-l629-l636]).
- **Vectors that know how to send themselves.** A response chunk carries callbacks to read itself into memory or to send itself to a socket ([`socket.h#L141-L180`][socket-h-l141-l180]), so one code path serves memory, files and pipes.
- **Cheap framing.** The common status codes are one HPACK byte ([`hpack.c#L456-L485`][hpack-c-l456-l485]).

These figures are the authors' comments, not measurements made for this page. See [benchmarks](./benchmarks.md).

---

## Lessons for `sparkles:http`

1. **Copy the priority queue, not the tree.** A bitmap over intrusive lists gives constant-time selection with no allocation. With RFC 9218, eight urgency lists suffice.
2. **Late binding works differently with completions.** H2O waits for writability before choosing. A completion loop submits the buffer and has already chosen. The equivalent is to keep at most one send in flight, size it from the congestion window or a fixed cap, and set `TCP_NOTSENT_LOWAT`; whether io_uring sends respect that limit needs a measurement (see [kernel I/O](./kernel-io.md)).
3. **Adopt the stateless-parser contract with its two rules**: carry `last_len`, and report "too many headers" separately from "malformed". Do not inherit bare LF, and do not leave nameless headers to the caller. See [HTTP/1 parsing](./http1-parsing.md).
4. **Grant connection reuse at one point**, when both directions are complete and nothing is left in the buffer. Every other exit closes.
5. **Budget resets and slow down** before closing; count peer-provoked resets like peer resets.
6. **Bound replies by pausing reads.** One rule covers `PING`, `SETTINGS` and window-update floods.
7. **Use the same limits in client and server.** Two of the advisories above exist because the client had none.
8. **Fold validation into decoding** in the Huffman table, and keep soft and hard errors apart.
9. **Zero-copy sends fit the owned-buffer model** better than H2O's own: the buffer is already in the operation until its completion arrives.

---

## Strengths

- Constant-time weighted scheduling and a working late-binding send path.
- Two-step graceful `GOAWAY`; refusal is propagated precisely.
- Validation, name interning and reference-counted values keep HPACK cheap and limit amplification.
- The parser's contract fits in one header file and is easy to embed.
- Abuse handling by proportion and delay, with few false positives by construction.

## Weaknesses

- No lingering close.
- The proxy never retries and uses one resolver thread.
- "Happy Eyeballs" is a sequence of attempts, not a race.
- Callback lifetimes produced many use-after-free advisories.
- No releases: users must track commits.
- The latency optimisation is unavailable with the libuv back end ([`socket.c#L781-L784`][socket-c-l781-l784]).

## Key design decisions and trade-offs

| Decision                                         | Rationale                                     | Trade-off                                          |
| ------------------------------------------------ | --------------------------------------------- | -------------------------------------------------- |
| Stateless HTTP/1 parser over a contiguous buffer | No state to corrupt; trivial to embed         | Re-parse on completion; growth copies; slices move |
| Lenient parser, framing left to the caller       | Speed and generality                          | Every caller must repeat the security rules        |
| Choose data only when the socket is writable     | A new high-priority response overtakes        | More wake-ups; needs `TCP_INFO` and tuning         |
| Bitmap-based deficit scheduler                   | Constant cost per frame                       | Tied to the deprecated RFC 7540 tree               |
| Copy DATA into the connection buffer             | One write per batch, simple record boundaries | One copy per payload byte                          |
| Delay, not close, when the reset budget is empty | Keeps legitimate cancelling clients           | The connection stays open to the attacker          |
| Never retry in the proxy                         | No risk of a duplicated side effect           | A stale pooled connection becomes a 502            |
| Pull-based generators                            | Backpressure needs no extra mechanism         | Handlers must be written as resumable callbacks    |
| io_uring for file reads only                     | Fixes the one blocking call in the loop       | Two asynchronous mechanisms in one process         |

---

## Sources

- [h2o/h2o][repo] at commit `52a347613224`, and [h2o/picohttpparser][pico-repo] at commit `dd573d8fa926`
- [H2O documentation][docs] and its [security advisories][adv]
- RFC 9112 [section 6.3][rfc9112-6.3]; RFC 9113 [section 6.8][rfc9113-6.8]
- Related pages: [nginx](./nginx.md) · [HAProxy](./haproxy.md) · [HTTP/1 parsing](./http1-parsing.md) · [HPACK](./hpack.md) · [Kernel I/O](./kernel-io.md) · [Security](./security.md)

<!-- References -->

[repo]: https://github.com/h2o/h2o/tree/52a347613224200d184b8272815bc5fa8cdd5878
[pico-repo]: https://github.com/h2o/picohttpparser/tree/dd573d8fa9264c646a400e96ce9f07dea6f156e4
[docs]: https://h2o.examp1e.net
[adv]: https://github.com/h2o/h2o/security/advisories
[adv-cg3c]: https://github.com/h2o/h2o/security/advisories/GHSA-cg3c-j8q5-285m
[adv-94mq]: https://github.com/h2o/h2o/security/advisories/GHSA-94mq-frrj-r7x5
[adv-7vg6]: https://github.com/h2o/h2o/security/advisories/GHSA-7vg6-f5pg-mf8h
[adv-c8f9]: https://github.com/h2o/h2o/security/advisories/GHSA-c8f9-9f3v-qwmw
[adv-vfx2]: https://github.com/h2o/h2o/security/advisories/GHSA-vfx2-6xv6-jrrq
[adv-vp77]: https://github.com/h2o/h2o/security/advisories/GHSA-vp77-fwxc-6qjj
[adv-x544]: https://github.com/h2o/h2o/security/advisories/GHSA-x544-mhr3-x6pm
[adv-hv3m]: https://github.com/h2o/h2o/security/advisories/GHSA-hv3m-rj3x-c3qw
[adv-qcrr]: https://github.com/h2o/h2o/security/advisories/GHSA-qcrr-wrhc-pgq9
[adv-67m7]: https://github.com/h2o/h2o/security/advisories/GHSA-67m7-gf4w-hw23
[adv-5v5r]: https://github.com/h2o/h2o/security/advisories/GHSA-5v5r-rghf-rm6q
[adv-2m7v]: https://github.com/h2o/h2o/security/advisories/GHSA-2m7v-gc89-fjqf
[adv-mrjm]: https://github.com/h2o/h2o/security/advisories/GHSA-mrjm-qq9m-9mjq
[rfc9112-6.3]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[rfc9113-6.8]: https://www.rfc-editor.org/rfc/rfc9113#section-6.8
[license]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/LICENSE
[readme-md]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/README.md
[version-h-l29]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/version.h#L29
[changes]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/Changes
[http2-directives-mt-l94-l97]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/srcdoc/configure/http2_directives.mt#L94-L97
[connection-c-l337-l352]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L337-L352
[evloop-c-h-l87-l113]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket/evloop.c.h#L87-L113
[evloop-c-h-l115-l116]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket/evloop.c.h#L115-L116
[connection-c-l1338-l1432]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1338-L1432
[socketpool-c-l485-l545]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L485-L545
[file-c-l251-l261]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/file.c#L251-L261
[io-uring-c-l208-l222]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/io_uring.c#L208-L222
[io-uring-c-l143-l150]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/io_uring.c#L143-L150
[file-directives-mt-l117-l134]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/srcdoc/configure/file_directives.mt#L117-L134
[file-c-l145-l174]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/file.c#L145-L174
[picohttpparser-c-l205-l231]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L205-L231
[picohttpparser-c-l423-l427]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L423-L427
[header-h-l31-l54]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/header.h#L31-L54
[http1-c-l663-l674]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L663-L674
[picohttpparser-c-l113-l140]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L113-L140
[picohttpparser-c-l155-l178]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L155-L178
[picohttpparser-c-l180-l203]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L180-L203
[picohttpparser-c-l367-l374]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L367-L374
[picohttpparser-c-l380-l397]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L380-L397
[picohttpparser-c-l310-l343]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L310-L343
[picohttpparser-c-l315-l322]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L315-L322
[picohttpparser-c-l323-l338]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L323-L338
[picohttpparser-c-l241-l250]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L241-L250
[picohttpparser-c-l563-l593]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L563-L593
[picohttpparser-c-l594-l655]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L594-L655
[picohttpparser-c-l662-l687]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L662-L687
[picohttpparser-c-l695-l706]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L695-L706
[http1-c-l347-l357]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L347-L357
[http1client-c-l459-l531]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L459-L531
[http1client-c-l572-l594]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L572-L594
[http1client-c-l322-l334]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L322-L334
[http2-h-l32-l39]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/http2.h#L32-L39
[connection-c-l782-l828]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L782-L828
[http2client-c-l487-l492]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http2client.c#L487-L492
[hpack-c-l85-l161]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L85-L161
[hpack-c-l441-l454]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L441-L454
[hpack-h-l30-l36]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/hpack.h#L30-L36
[hpack-c-l546-l553]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L546-L553
[hpack-c-l949-l954]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L949-L954
[hpack-c-l925-l948]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L925-L948
[connection-c-l1009-l1013]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1009-L1013
[connection-c-l838-l845]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L838-L845
[h2o-h-l70-l73]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o.h#L70-L73
[http2client-c-l124-l134]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http2client.c#L124-L134
[http2client-c-l1415-l1422]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http2client.c#L1415-L1422
[config-c-l197-l205]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/core/config.c#L197-L205
[proxy-c-l764-l771]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/configurator/proxy.c#L764-L771
[http2client-c-l153-l159]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http2client.c#L153-L159
[scheduler-c]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/scheduler.c
[scheduler-c-l26-l31]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/scheduler.c#L26-L31
[scheduler-c-l48-l125]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/scheduler.c#L48-L125
[stream-c-l250-l282]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/stream.c#L250-L282
[connection-c-l65-l75]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L65-L75
[connection-c-l1652-l1683]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1652-L1683
[connection-c-l1602-l1608]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1602-L1608
[socket-c-l2009-l2041]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L2009-L2041
[util-c-l932-l943]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/core/util.c#L932-L943
[httpclient-c-l239-l268]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/httpclient.c#L239-L268
[h2o-h-l88-l97]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o.h#L88-L97
[socket-c-l2127-l2140]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L2127-L2140
[connection-c-l1445-l1463]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1445-L1463
[socket-c-l652-l716]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L652-L716
[socket-c-l805-l825]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L805-L825
[socket-c-l718-l758]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L718-L758
[socket-c-l204]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L204
[evloop-c-h-l481-l558]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket/evloop.c.h#L481-L558
[socket-c-l545-l560]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L545-L560
[socketpool-c-l448-l463]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L448-L463
[socketpool-c-l513-l543]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L513-L543
[socketpool-c-l132-l149]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L132-L149
[socketpool-c-l335-l337]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L335-L337
[http2client-c-l169-l200]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http2client.c#L169-L200
[http2client-c-l818-l839]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http2client.c#L818-L839
[http1client-c-l154-l173]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L154-L173
[http1client-c-l225-l232]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L225-L232
[http1client-c-l606-l612]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L606-L612
[http1client-c-l595-l600]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L595-L600
[hostinfo-c-l51]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/hostinfo.c#L51
[socketpool-c-l444-l445]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L444-L445
[connect-c-l397-l409]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/connect.c#L397-L409
[h2o-h-l70-l87]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o.h#L70-L87
[http2-common-h-l79-l81]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/http2_common.h#L79-L81
[config-c-l189-l191]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/core/config.c#L189-L191
[http1-c-l854-l861]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L854-L861
[http1-c-l827-l838]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L827-L838
[proxy-c-l594-l610]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/core/proxy.c#L594-L610
[http1-c-l1093-l1097]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L1093-L1097
[socketpool-c-l369-l392]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socketpool.c#L369-L392
[connection-c-l77-l128]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L77-L128
[http1-c-l150-l156]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L150-L156
[memory-c-l191-l222]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/memory.c#L191-L222
[memory-c-l224-l246]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/memory.c#L224-L246
[memory-c-l129-l153]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/memory.c#L129-L153
[socket-c-l184-l190]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L184-L190
[memory-c-l437-l486]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/memory.c#L437-L486
[http1-c-l477-l493]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http1.c#L477-L493
[connection-c-l1516-l1523]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1516-L1523
[main-c-l350-l360]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/src/main.c#L350-L360
[connection-c-l1150-l1165]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L1150-L1165
[httpclient-h-l42]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/httpclient.h#L42
[connection-c-l205-l235]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L205-L235
[evloop-c-h-l241-l264]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket/evloop.c.h#L241-L264
[epoll-c-h-l75-l156]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket/evloop/epoll.c.h#L75-L156
[http1client-c-l629-l636]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/http1client.c#L629-L636
[socket-h-l141-l180]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/socket.h#L141-L180
[hpack-c-l456-l485]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/hpack.c#L456-L485
[socket-c-l781-l784]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket.c#L781-L784
