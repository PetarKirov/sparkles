# nginx (C)

The multi-process, readiness-driven web server and reverse proxy: a decade and a half of small, documented decisions about bounding what one client can cost, and a public record of the bugs that remained.

| Field               | Value                                                                                               |
| ------------------- | --------------------------------------------------------------------------------------------------- |
| Language            | C                                                                                                   |
| License             | BSD-2-Clause ([`LICENSE`][license])                                                                 |
| Repository          | [nginx/nginx][repo]                                                                                 |
| Documentation       | [Directive reference][docs-core] · [Development guide][docs-dev] · [Security advisories][adv]       |
| Category            | Origin server, reverse proxy, cache                                                                 |
| Version studied     | `1.31.12` in development ([`nginx.h#L13`][nginx-h-l13]), commit `bf52e2adfa31` of December 29, 2026 |
| Client side studied | The `upstream` layer: HTTP/1.1 keep-alive pool and the HTTP/2 proxy module                          |
| Pattern             | One process per core, non-blocking sockets, callbacks on readiness events                           |
| Protocol core shape | Resumable state machines reading from a buffer, coupled to connection and request structures        |

> The version is a mainline development snapshot. Defaults changed in the 1.29 and 1.31 series (upstream keep-alive on by default, `proxy_http_version 1.1`, RFC 9218 priorities, chunked-overhead limit), so older descriptions of nginx no longer match it.

---

## Overview

### What it solves

nginx serves very many mostly idle connections with a fixed number of processes. Two costs decide whether that works: the memory an idle or slow connection holds, and the CPU a client can make the server spend per byte it sends. Most of the constants on this page exist to bound one of the two.

For `sparkles:http` it is useful in three roles: as a server whose limits have been tuned against real clients, as an HTTP client (the `upstream` layer) whose reuse and retry rules are explicit, and as a list of failures in both that led to code changes.

### Design philosophy

The development guide states the constraint everything else follows from ([development guide][docs-dev]):

> _"Most libraries out there are synchronous and blocking by nature. … As a result, when a request is processed with such library, whole nginx worker is blocked, thus destroying performance."_

The second principle is visible as a comment where a connection has no data yet ([`ngx_http_request.c#L450-L460`][ngx-http-request-c-l450-l460]):

> _"We are trying to not hold c->buffer's memory for an idle connection."_

And the third, from the commit that introduced traffic-based flood detection ([`af0e284b967d`][c-flood]), is that abuse is defined as a ratio, not as a list of bad frames:

> _"As long as total traffic is many times larger than payload traffic, we consider this to be a flood."_

---

## How it works

A master process opens listening sockets and starts workers. Each worker runs one event loop ([`ngx_process_cycle.c#L729-L779`][ngx-process-cycle-c-l729-l779]) over a preallocated array of `worker_connections` connection slots (default 512, [`ngx_event.c#L1330`][ngx-event-c-l1330]). An event carries a function pointer; "what happens next" on a connection is whichever `handler` is stored in its read and write events.

A request passes through these handlers:

```text
accept -> ngx_http_init_connection            arm client_header_timeout, no buffer yet
       -> ngx_http_wait_request_handler       first bytes: allocate 1 KiB; EAGAIN: free it again
       -> ngx_http_process_request_line       resumable parser, header buffers grow 4 x 8 KiB
       -> ngx_http_process_request_headers
       -> ngx_http_process_request            framing decision (Content-Length / chunked)
       -> ngx_http_core_run_phases            array of (checker, handler), index in the request
       -> output filter chain                 header, chunked/HTTP/2, write filter
       -> ngx_http_finalize_connection        keep-alive | lingering close | close
```

The request itself is a **phase machine**. Eleven phases are declared ([`ngx_http_core_module.h#L110-L130`][ngx-http-core-module-h-l110-l130]) and flattened at configuration time into one array of handlers. Running a request is a loop over that array:

```c
// src/http/ngx_http_core_module.c — ngx_http_core_run_phases (abridged)
ph = cmcf->phase_engine.handlers;

while (ph[r->phase_handler].checker) {
    rc = ph[r->phase_handler].checker(r, &ph[r->phase_handler]);
    if (rc == NGX_OK) {
        return;
    }
}
```

`r->phase_handler`, an integer, is the entire suspended state of the pipeline ([`ngx_http_core_module.c#L893-L913`][ngx-http-core-module-c-l893-l913]). A handler that must wait returns `NGX_AGAIN` or `NGX_DONE`; the loop exits, and because the write handler is this same function, the next event resumes at the same index. A runtime with stackful fibers does not need this construction; its value here is as evidence of how little state an HTTP pipeline has to keep between waits.

---

## Architecture & I/O boundary

- **Not sans-I/O.** Parsers work on an `ngx_buf_t` and perform no reads themselves, which makes them close to [sans-I/O](./concepts.md#sans-io), but they write results directly into `ngx_http_request_t`, and the callers around them mix parsing, timers, `recv` and logging. Nothing in the tree lets the HTTP/2 state machine run without a connection object.
- **Concurrency.** Processes, not threads. Workers share listening sockets, or with `reuseport` each gets its own clone of the listener ([`ngx_connection.c#L98-L131`][ngx-connection-c-l98-l131]). `accept_mutex` and `multi_accept` are both off by default ([`ngx_event.c#L1338-L1340`][ngx-event-c-l1338-l1340]). Connections never move between workers; there is no cross-worker upstream pool.
- **I/O backend.** `epoll`, `kqueue`, `eventport`, `/dev/poll`, `poll`, `select` and Windows variants. This tree contains no `io_uring` backend. File reads can go to a thread pool or Linux AIO; the socket path is readiness only.
- **Stale events.** A closed and reused connection slot could receive an event meant for its predecessor within the same `epoll_wait` batch. nginx flips an `instance` bit on every reuse and compares it with the bit stored in the event ([`ngx_connection.c#L1252-L1258`][ngx-connection-c-l1252-l1258]). A completion loop has the same problem with late completions, and needs a generation counter for the same reason.
- **HTTP/2 behind an HTTP/1 shape.** Each HTTP/2 stream gets a synthetic `ngx_connection_t` with its own read and write events ([`ngx_http_v2.c#L3067-L3206`][ngx-http-v2-c-l3067-l3206]) so the request pipeline, filters and timeouts are reused unchanged. This cost several bugs about streams closing with queued frames, for example [`49709f75b262`][c-leak].

---

## HTTP/1.1 parsing & framing

**Parser.** Hand-written `switch` state machines ([`ngx_http_parse.c#L104-L139`][ngx-http-parse-c-l104-l139]) that save `state` in the request and resume at the next byte, so no byte is examined twice however slowly it arrives. Methods are recognised by comparing unaligned 32-bit words. The header-line parser computes a hash and a lower-cased copy of the name while scanning ([`ngx_http_parse.c#L966-L971`][ngx-http-parse-c-l966-l971]), so lookup in the header table needs no second pass. There is no SIMD.

**What is accepted.** By default:

| Input                                            | nginx at this commit                                                                                                                         |
| ------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------- |
| Bare LF ending a header line                     | Accepted ([`ngx_http_parse.c#L1040-L1065`][ngx-http-parse-c-l1040-l1065])                                                                    |
| Bare LF inside chunked framing                   | Rejected since 1.29.4 ([`changes.xml#L2057`][changes-xml-l2057])                                                                             |
| Header line without a colon                      | Rejected since 1.31.9 ([`changes.xml#L383`][changes-xml-l383])                                                                               |
| NUL in a header value                            | Rejected ([`ngx_http_parse.c#L1049-L1051`][ngx-http-parse-c-l1049-l1051])                                                                    |
| Name with characters outside the allowed set     | Header silently dropped while `ignore_invalid_headers` is on (default) ([`ngx_http_request.c#L1483-L1492`][ngx-http-request-c-l1483-l1492])  |
| `_` in a header name                             | Treated as invalid unless `underscores_in_headers` is on ([`ngx_http_core_module.c#L3650-L3651`][ngx-http-core-module-c-l3650-l3651])        |
| Several spaces before the request target         | Accepted ([`ngx_http_parse.c#L289-L311`][ngx-http-parse-c-l289-l311])                                                                        |
| `Content-Length` together with chunked           | 400 ([`ngx_http_request.c#L2057-L2078`][ngx-http-request-c-l2057-l2078]), since 1.21.1                                                       |
| `Transfer-Encoding` other than exactly `chunked` | 501, same lines; on HTTP/1.0 a 400 ([`ngx_http_request.c#L2048-L2055`][ngx-http-request-c-l2048-l2055])                                      |
| Missing `Host` on HTTP/1.1; duplicate `Host`     | 400 ([`ngx_http_request.c#L2028-L2033`][ngx-http-request-c-l2028-l2033], [`ngx_http_request.c#L1867-L1875`][ngx-http-request-c-l1867-l1875]) |
| `Connection` value                               | Substring search for `close` then `keep-alive`, not token parsing ([`ngx_http_request.c#L1912-L1926`][ngx-http-request-c-l1912-l1926])       |

Silently dropping a suspicious header is a policy a proxy can defend and a client library cannot: the caller never learns that a header vanished.

**Chunked decoding** checks the size accumulator before each shift ([`ngx_http_parse.c#L2259-L2262`][ngx-http-parse-c-l2259-l2262]). It also computes `ctx->length`, the smallest number of bytes that must still arrive for the body to be complete ([`ngx_http_parse.c#L2414-L2458`][ngx-http-parse-c-l2414-l2458]). The reader never asks the socket for more than that, so an unread pipelined request is not pulled into the body buffer. For owned-buffer receives this is a good way to size the next operation.

**Upstream responses** are framed strictly: duplicate `Content-Length`, `Content-Length` with `Transfer-Encoding`, and unparsable lengths are errors ([`ngx_http_upstream.c#L5027-L5064`][ngx-http-upstream-c-l5027-l5064]).

---

## HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

**Frame reader.** One receive buffer per worker process, 256 KiB by default ([`ngx_http_v2_module.c#L306`][ngx-http-v2-module-c-l306]), is shared by every HTTP/2 connection in that worker ([`ngx_http_v2.c#L223-L232`][ngx-http-v2-c-l223-l232]). Each frame state consumes what is there; if a fixed-size element is cut off, at most 16 bytes are copied into the connection ([`ngx_http_v2.c#L2673-L2699`][ngx-http-v2-c-l2673-l2699], [`ngx_http_v2.h#L18`][ngx-http-v2-h-l18]) and the handler is stored for the next read. A connection waiting mid-frame therefore holds 16 bytes instead of a buffer. This depends on readiness: the kernel only writes into the buffer during the `recv` call. With completion receives the buffer belongs to the kernel while the operation is pending, so the equivalent is a provided-buffer ring, not a shared static buffer.

**HPACK.** The decoder table is a 4096-byte ring plus a growable array of entry pointers ([`ngx_http_v2_table.c#L200-L298`][ngx-http-v2-table-c-l200-l298]); values that wrap around the ring end are handled by copying each dynamic hit into the request pool. A peer size update above 4096 is an error ([`ngx_http_v2_table.c#L341-L346`][ngx-http-v2-table-c-l341-l346]). Huffman decoding is a table-driven state machine. The encoder never adds to a dynamic table: response fields are sent as literals without indexing ([`ngx_http_v2_filter_module.c#L784-L791`][ngx-http-v2-filter-module-c-l784-l791]), and when the peer changes its table size nginx answers with a size update to 0 ([`ngx_http_v2_filter_module.c#L740-L745`][ngx-http-v2-filter-module-c-l740-l745]). Stateless encoding removes a class of synchronisation bugs and lets a response's header block be encoded before its turn to be written.

**Receive flow control.** The connection window is opened to 2^31-1 immediately after `SETTINGS` ([`ngx_http_v2.c#L274-L283`][ngx-http-v2-c-l274-l283]) and topped up when it falls below a quarter ([`ngx_http_v2.c#L984-L997`][ngx-http-v2-c-l984-l997]); it is effectively disabled. Limits are per stream: `INITIAL_WINDOW_SIZE` is `http2_body_preread_size` (64 KiB), the amount a client may send before the request has chosen a handler. When the handler reads the body in buffered mode the stream window is also opened to the maximum, because nginx spills bodies to disk ([`ngx_http_v2.c#L4217-L4244`][ngx-http-v2-c-l4217-l4244]). In unbuffered mode the window is credited only after the consumer has emptied the buffer ([`ngx_http_v2.c#L4637-L4673`][ngx-http-v2-c-l4637-l4673]). Worst-case memory is thus streams × preread size: 128 × 64 KiB = 8 MiB per connection at defaults.

**Send flow control.** A stream's send window is signed, with the reason in a comment: a smaller `SETTINGS_INITIAL_WINDOW_SIZE` can drive it negative ([`ngx_http_v2.h#L190-L195`][ngx-http-v2-h-l190-l195]).

**Scheduling.** Since 1.31.7 nginx implements RFC 9218 urgency and incremental ([`changes.xml#L726`][changes-xml-l726]), advertises `SETTINGS_NO_RFC7540_PRIORITIES`, and ignores `PRIORITY` frames. The scheduler is not a queue of streams but an ordered insertion of frames into one linked list ([`ngx_http_v2.h#L242-L262`][ngx-http-v2-h-l242-l262]):

```c
// src/http/v2/ngx_http_v2.h — ngx_http_v2_stream_precedes (abridged)
if (a->urgency != b->urgency) {
    return a->urgency < b->urgency;
}
if (a->incremental != b->incremental) {
    return !a->incremental;
}
return s->node->id <= stream->node->id;
```

`DATA` frames are at most `http2_chunk_size` (8 KiB, [`ngx_http_v2_module.c#L380`][ngx-http-v2-module-c-l380]), the granularity at which a more urgent stream can overtake. `HEADERS` and control frames are marked `blocked` and never reordered, because HPACK state depends on their order. RFC 7540's dependency tree is gone; see [stream priority](./concepts.md#stream-priority).

**Server push** was removed in 1.25.1 ([`changes.xml#L3196`][changes-xml-l3196]).

**As an HTTP/2 client.** `proxy_http_version 2` arrived in 1.29.4 ([`changes.xml#L2019`][changes-xml-l2019]). It runs **one active stream per connection**. The connection is cached between requests, and a frame for any other stream is an error ([`ngx_http_proxy_v2_module.c#L2193-L2201`][ngx-http-proxy-v2-module-c-l2193-l2201]). The preface is a constant byte string: header table size 0, push off, windows at maximum ([`ngx_http_proxy_v2_module.c#L203-L213`][ngx-http-proxy-v2-module-c-l203-l213]). A connection goes back to the pool only when the output is closed, nothing is blocked, no `GOAWAY` was seen and the frame parser is at a frame boundary ([`ngx_http_proxy_v2_module.c#L2163-L2170`][ngx-http-proxy-v2-module-c-l2163-l2170]). That predicate is worth copying even for a multiplexing client.

---

## TLS & ALPN

- OpenSSL-compatible libraries only, driven through non-blocking `SSL_read`/`SSL_write` on the socket. TLS 1.2 and 1.3 are the default versions ([`ngx_event_openssl.h#L208`][ngx-event-openssl-h-l208]), the cipher string is `HIGH:!aNULL:!MD5` ([`ngx_http_ssl_module.c#L21`][ngx-http-ssl-module-c-l21]), 0-RTT is off, and renegotiation is refused.
- `SSL_MODE_RELEASE_BUFFERS` is set so idle connections do not keep OpenSSL's record buffers ([`ngx_event_openssl.c#L406-L412`][ngx-event-openssl-c-l406-l412]).
- **Record sizing.** The output chain is coalesced into a 16 KiB buffer before `SSL_write` ([`ngx_event_openssl.h#L214`][ngx-event-openssl-h-l214], [`ngx_event_openssl.c#L3022-L3282`][ngx-event-openssl-c-l3022-l3282]). This costs a copy and buys full records and few system calls. `ssl_buffer_size` is fixed per server; there is no adaptive record sizing like [H2O's](./h2o.md#tls-alpn).
- **kTLS.** If the library reports kernel transmit offload, file chunks are sent with `SSL_sendfile` ([`ngx_event_openssl.c#L2214-L2222`][ngx-event-openssl-c-l2214-l2222], [`ngx_event_openssl.c#L3532-L3560`][ngx-event-openssl-c-l3532-l3560]).
- **Session identity.** CVE-2025-23419 was a TLS 1.3 session resumed in a different virtual server, bypassing client-certificate checks ([`changes.xml#L2516`][changes-xml-l2516]). A session cache, like a connection pool, must be keyed by the full authentication context.
- **Plain text before the handshake.** CVE-2026-1642: an attacker on the path to an HTTPS upstream could inject a plain-text response that nginx accepted before TLS had started. The fix is one check: a response while `u->ssl && c->ssl == NULL` is an error ([`ngx_http_upstream.c#L2562-L2569`][ngx-http-upstream-c-l2562-l2569]). Affected versions were 1.3.0 to 1.29.4 ([advisories][adv]).

---

## Connection lifecycle

### Client-facing connections

A connection is reused unless one of three limits is reached: idle time (75 s), number of requests (1000), total age (1 h) ([`ngx_http_core_module.c#L1390-L1405`][ngx-http-core-module-c-l1390-l1405]). The request-count limit exists because of the allocator, as the documentation says ([`keepalive_requests`][docs-kar]):

> _"Closing connections periodically is necessary to free per-connection memory allocations."_

**Lingering close.** Closing a TCP socket with unread input makes the kernel send RST, which can destroy a response the client has not read. If a request had a body, unread bytes remain, the socket is readable or the connection was pipelined, nginx sends `close_notify`, calls `shutdown(SHUT_WR)`, then reads and discards into a 4 KiB stack buffer, for at most 30 s in total and 5 s between reads ([`ngx_http_request.c#L3055-L3065`][ngx-http-request-c-l3055-l3065], [`ngx_http_request.c#L3720-L3848`][ngx-http-request-c-l3720-l3848]). HTTP/2 connections got the same treatment in 1.19.1.

**Reuse under pressure.** Idle and lingering connections are linked in a "reusable" list. When fewer than 1/16 of the connection slots are free, up to 32 of the oldest are closed ([`ngx_connection.c#L1404-L1458`][ngx-connection-c-l1404-l1458]). This turns idle-connection exhaustion into shorter keep-alive instead of refused connections.

**Graceful shutdown.** The worker closes listeners, closes idle connections, and exits when no timers remain. `worker_shutdown_timeout` has no default, so by default draining is unbounded ([`nginx.c#L1190`][nginx-c-l1190], [`ngx_cycle.c#L1437-L1451`][ngx-cycle-c-l1437-l1451]). For HTTP/2 a single `GOAWAY` with the real last stream id is sent ([`ngx_http_v2.c#L2944-L2969`][ngx-http-v2-c-l2944-l2969]); the two-step form that [RFC 9113 §6.8][rfc9113-goaway] recommends for shutting down without losing in-flight requests is not used.

### Upstream pool

Since 1.29.7 every upstream has a pool by default: 32 idle connections per worker, 60 s idle, 1 h age, 1000 requests ([`ngx_http_upstream_keepalive_module.c#L548-L556`][ngx-http-upstream-keepalive-module-c-l548-l556]). A connection returns to the pool only if the response ended cleanly, no error or EOF is pending, and the **request** was completely sent ([`ngx_http_upstream_keepalive_module.c#L296-L329`][ngx-http-upstream-keepalive-module-c-l296-l329]).

Two details:

- **The key is the socket address.** The balancer chooses a peer, then the cache is searched linearly for the same `sockaddr` ([`ngx_http_upstream_keepalive_module.c#L229-L249`][ngx-http-upstream-keepalive-module-c-l229-l249]). SNI, verification settings and ALPN are not in the key. The `local` tag, implied by the new default, separates locations. A general client cannot use an address as the key; see [connection pool](./concepts.md#connection-pool).
- **Idle liveness.** The idle connection stays registered for reads; any event leads to `recv(…, 1, MSG_PEEK)`, and anything other than `EAGAIN` closes it ([`ngx_http_upstream_keepalive_module.c#L395-L435`][ngx-http-upstream-keepalive-module-c-l395-l435]). Data on an idle HTTP/1.1 connection is a protocol violation, so data and EOF are treated alike.

### Retries

`proxy_next_upstream` defaults to `error timeout`, with no limit on tries or total time ([`ngx_http_proxy_module.c#L3849-L3853`][ngx-http-proxy-module-c-l3849-l3853], [`ngx_http_proxy_module.c#L3704`][ngx-http-proxy-module-c-l3704], [`ngx_http_proxy_module.c#L3740`][ngx-http-proxy-module-c-l3740]). The decision is one function ([`ngx_http_upstream.c#L4720-L4730`][ngx-http-upstream-c-l4720-l4730]):

```c
// src/http/ngx_http_upstream.c — ngx_http_upstream_next (abridged)
if (u->request_sent
    && (r->method & (NGX_HTTP_POST|NGX_HTTP_LOCK|NGX_HTTP_PATCH)))
{
    ft_type |= NGX_HTTP_UPSTREAM_FT_NON_IDEMPOTENT;
}

if (u->peer.tries == 0
    || ((u->conf->next_upstream & ft_type) != ft_type)
    || (u->request_sent && r->request_body_no_buffering)
    || (timeout && ngx_current_msec - u->peer.start_time >= timeout))
```

The rule has three parts that carry over to any client: a request nothing of which was sent is always replayable; a sent request is replayable only if its method is not on a deny list; and a streamed body is never replayable. All of it applies only until the first response byte has gone to the client. A failure on a **cached** connection earns an extra try ([`ngx_http_upstream.c#L4669-L4672`][ngx-http-upstream-c-l4669-l4672]), because the likely cause is the keep-alive race and not the server. The deny list (`POST`, `LOCK`, `PATCH`) means an unknown extension method is retried; RFC 9110 defines idempotency the other way round, by naming the [idempotent methods](./concepts.md#safe-and-idempotent-methods).

**Names.** Addresses in the configuration are resolved at start; the built-in asynchronous resolver handles run-time names. All addresses become peers in round-robin order, tried one after another. There is no [Happy Eyeballs](./concepts.md#happy-eyeballs) race: with the default `proxy_connect_timeout` of 60 s ([`ngx_http_proxy_module.c#L3731-L3738`][ngx-http-proxy-module-c-l3731-l3738]) a silent first address costs a minute.

---

## Memory, buffers & backpressure

**Pools.** Connection, request and stream each own a bump allocator ([`ngx_palloc.c#L148-L210`][ngx-palloc-c-l148-l210]). Requests above a page go to `malloc` and are linked for freeing with the pool ([`ngx_palloc.c#L213-L249`][ngx-palloc-c-l213-l249]); only those can be freed early ([`ngx_palloc.c#L277-L294`][ngx-palloc-c-l277-l294]). Allocation is a pointer addition, freeing a request is one call, and cleanup handlers run first ([`ngx_palloc.c#L46-L96`][ngx-palloc-c-l46-l96]). The cost is that an arena never shrinks while its owner lives, which is why connections are closed after 1000 requests and why a stream of tiny zero-length headers was a memory exhaustion attack (CVE-2019-9516).

**Header buffers.** The first buffer is 1 KiB from the connection pool. When full, `large_client_header_buffers` (4 × 8 KiB) come in. One line must fit in one buffer, only the unfinished line is copied, and completed lines stay where they were parsed ([`ngx_http_request.c#L1649-L1814`][ngx-http-request-c-l1649-l1814]). Because the parser stores raw pointers into the buffer, moving the line means relocating about a dozen pointers by hand ([`ngx_http_request.c#L1745-L1809`][ngx-http-request-c-l1745-l1809]). Offsets would need no relocation.

**Buffer chains.** Output is a linked list of `ngx_buf_t`, each a slice of memory or a file range with flags such as `flush`, `sync` and `last_buf` ([`ngx_buf.h#L20-L62`][ngx-buf-h-l20-l62]). Filters pass chains; the write filter holds data until 1460 bytes, a flush or the last buffer ([`ngx_http_write_filter_module.c#L213-L221`][ngx-http-write-filter-module-c-l213-l221]).

**Backpressure in the proxy.** With buffering on (default), the response is read into 8 page-size buffers, then into a temporary file; reading stops when buffers and file are full ([`ngx_event_pipe.c#L224-L301`][ngx-event-pipe-c-l224-l301]). With buffering off one buffer is passed through and the upstream socket is simply not read while the client is slow. See [backpressure](./concepts.md#backpressure).

---

## Limits & hardening

| Setting                                     | Default                                    | Source                                                                                                                                     |
| ------------------------------------------- | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `client_header_timeout`                     | 60 s, whole header                         | [`ngx_http_core_module.c#L3628-L3629`][ngx-http-core-module-c-l3628-l3629]                                                                 |
| `client_header_buffer_size`                 | 1 KiB                                      | [`ngx_http_core_module.c#L3630-L3631`][ngx-http-core-module-c-l3630-l3631]                                                                 |
| `large_client_header_buffers`               | 4 × 8 KiB                                  | [`ngx_http_core_module.c#L3632-L3634`][ngx-http-core-module-c-l3632-l3634]                                                                 |
| `max_headers`                               | 1000                                       | [`ngx_http_core_module.c#L3643`][ngx-http-core-module-c-l3643]                                                                             |
| `client_max_body_size`                      | 1 MiB                                      | [`ngx_http_core_module.c#L3933-L3934`][ngx-http-core-module-c-l3933-l3934]                                                                 |
| `client_body_buffer_size`                   | 2 pages                                    | [`ngx_http_core_module.c#L3935-L3937`][ngx-http-core-module-c-l3935-l3937]                                                                 |
| `client_body_timeout`, `send_timeout`       | 60 s between two ops                       | [`ngx_http_core_module.c#L3938-L3939`][ngx-http-core-module-c-l3938-l3939], [`ngx_http_core_module.c#L3979`][ngx-http-core-module-c-l3979] |
| `keepalive_timeout` / `_requests` / `_time` | 75 s / 1000 / 1 h                          | [`ngx_http_core_module.c#L3988-L3997`][ngx-http-core-module-c-l3988-l3997]                                                                 |
| `lingering_time` / `lingering_timeout`      | 30 s / 5 s                                 | [`ngx_http_core_module.c#L4000-L4003`][ngx-http-core-module-c-l4000-l4003]                                                                 |
| `http2_max_concurrent_streams`              | 128                                        | [`ngx_http_v2_module.c#L346-L347`][ngx-http-v2-module-c-l346-l347]                                                                         |
| `http2_body_preread_size`                   | 64 KiB                                     | [`ngx_http_v2_module.c#L349`][ngx-http-v2-module-c-l349]                                                                                   |
| Chunked framing overhead                    | received / 8 > decoded + 1 MiB is an error | [`ngx_http_request_body.c#L1266-L1276`][ngx-http-request-body-c-l1266-l1276]                                                               |
| HTTP/2 overhead                             | total / 8 > payload + 1 MiB closes         | [`ngx_http_v2.c#L430-L436`][ngx-http-v2-c-l430-l436]                                                                                       |
| HTTP/2 allocated frames                     | 10000 per connection                       | [`ngx_http_v2_filter_module.c#L1340-L1356`][ngx-http-v2-filter-module-c-l1340-l1356]                                                       |
| HTTP/2 idle transitions                     | 10 × `keepalive_requests`                  | [`ngx_http_v2.c#L4935-L4940`][ngx-http-v2-c-l4935-l4940]                                                                                   |
| HTTP/2 new streams in one read event        | 2 × concurrent streams, then refused       | [`ngx_http_v2.c#L1279-L1285`][ngx-http-v2-c-l1279-l1285]                                                                                   |
| HTTP/2 refused streams                      | max(concurrent streams, 100), then close   | [`ngx_http_v2.c#L1362-L1366`][ngx-http-v2-c-l1362-l1366]                                                                                   |

`client_header_timeout` is one timer for the complete header, which is what stops slow-header attacks. The body timeout restarts with each read, so a client that sends one byte every 59 s keeps a body open; there is no minimum rate in core.

**HTTP/2 header limits.** One field may not exceed one large buffer and the whole block may not exceed count × size, both counted after decoding; either closes the connection with `ENHANCE_YOUR_CALM` ([`ngx_http_v2.c#L1533-L1538`][ngx-http-v2-c-l1533-l1538], [`ngx_http_v2.c#L1748-L1757`][ngx-http-v2-c-l1748-l1757]). `SETTINGS_MAX_HEADER_LIST_SIZE` is not advertised, so a client learns the limit by losing the connection. `CONTINUATION` frames are merged in the receive buffer by moving the unread bytes over the 9-byte frame header ([`ngx_http_v2.c#L1934-L1993`][ngx-http-v2-c-l1934-l1993]); a flood of them is bounded by the decoded-size limit and the overhead ratio, not by a count.

**CVEs that changed the design.**

| Issue                                       | Mechanism                                                                                       | Change                                                                                            |
| ------------------------------------------- | ----------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| CVE-2018-16843, CVE-2018-16844              | Control frames queued to a peer that does not read; idle/active flapping                        | Frame cap ([`8ec4146e1aad`][c-ctl]), idle cap ([`60b93594cca9`][c-idle])                          |
| CVE-2019-9511, CVE-2019-9513, CVE-2019-9516 | Tiny windows producing many `DATA` frames; priority shuffling; zero-length headers              | `DATA` frames counted too ([`a987f81dd192`][c-data]), ratio check                                 |
| Rapid reset (2023)                          | Streams opened and reset within one read                                                        | `new_streams` and `refused_streams` counters in 1.25.3 ([`changes.xml#L3046`][changes-xml-l3046]) |
| CVE-2026-123007                             | A cancelled stream refunded unsent bytes to the connection window, which could then pass 2^31-1 | `send_queued` included in the overflow check ([`ngx_http_v2.c#L2568`][ngx-http-v2-c-l2568])       |
| CVE-2026-42926                              | `proxy_set_body` over 16 MiB overflowed the 24-bit frame length; the rest was parsed as frames  | Split into frames ([`changes.xml#L1419`][changes-xml-l1419])                                      |
| CVE-2026-123633                             | Stream creation while connection slots were short reused the connection itself                  | Reusable flag cleared first ([`changes.xml#L243`][changes-xml-l243])                              |

The 1.25.3 change is described in the changelog only as "improved detection of misbehaving clients", and CVE-2023-44487 does not appear on nginx's advisory page. CVE-2026-123007 is the most instructive entry: the window arithmetic was correct for received updates and wrong for the _refund_ path of cancellation, and it survived from 1.9.5 to 1.31.8.

---

## Performance techniques

- **Writing.** `writev` with up to 64 vectors ([`ngx_os.h#L58`][ngx-os-h-l58]), then `sendfile` for file ranges, capped at 2 MiB per call by default so one fast client cannot occupy the worker ([`ngx_http_core_module.c#L3959-L3960`][ngx-http-core-module-c-l3959-l3960]). The Linux sender repeats until an explicit `EAGAIN`, because a short `sendfile` count does not say why it was short ([`ngx_linux_sendfile_chain.c#L209-L219`][ngx-linux-sendfile-chain-c-l209-l219]).
- **Segment control.** `TCP_CORK` joins headers with the first file bytes; `TCP_NODELAY` is on by default for the tail.
- **Fairness.** If a write made progress but data remains, the write event is posted to the _next_ loop iteration ([`ngx_http_write_filter_module.c#L335-L337`][ngx-http-write-filter-module-c-l335-l337]).
- **Zero-copy framing.** An HTTP/2 `DATA` frame refers to the response buffer through "shadow" buffers; only the 9-byte header is new memory ([`ngx_http_v2_filter_module.c#L1291-L1321`][ngx-http-v2-filter-module-c-l1291-l1321]).
- **Recycling.** Frames, chain links and frame-header buffers go to free lists on the stream or pool.
- **Coalescing small chunks.** Chunks up to 128 bytes are copied together rather than kept as separate buffers ([`ngx_http_request_body.c#L1162-L1183`][ngx-http-request-body-c-l1162-l1183]).

---

## Lessons for `sparkles:http`

1. **Budget overhead as a ratio.** `total / 8 > payload + 1 MiB` is one comparison per read and covers floods nobody has named yet. nginx later reused it for chunked bodies. Combine it with counts for work that is not proportional to bytes: refused streams, new streams per batch, idle transitions, queued frames.
2. **Bound every queue the peer can fill without reading.** Control replies need a hard cap per connection, independent of flow control.
3. **Store offsets, not pointers, in parse results.** Header relocation is then a buffer move, and it fits an API in which the buffer is moved into an operation and back.
4. **Treat window refunds as part of the window invariant.** Model `available + queued <= 2^31-1` as one checked type, and test cancellation with queued data against it.
5. **Do not share a receive buffer between connections.** Use a provided-buffer ring for idle connections and keep only a small carry-over for split frame elements.
6. **Pool key.** Scheme, host, port, the complete TLS policy (SNI, trust, client identity, ALPN), proxy and any local bind; never only the address.
7. **Return-to-pool predicate.** Request fully sent, response fully consumed, parser at a boundary, no `GOAWAY`/`Connection: close`, no unread bytes, age and count below limits.
8. **Retry as a table.** Nothing sent; reused connection closed before any response byte; idempotent method; replayable body. Use an allow list of methods.
9. **Cancel cleanly.** Bugs [`bcd1a01d3bf5`][c-stale] and [`cd12dc4f1248`][c-unsent] left control frames or body bytes of a failed attempt in the buffers of the next. Per-attempt state belongs in a scope that ends with the attempt.
10. **Lingering close belongs in the server from the first version**, and it needs both a total and a per-read limit. With io_uring it is a shutdown followed by receives into a small shared discard buffer under one deadline.
11. **A request pool needs a second rule for long connections.** Connection-lifetime data must be fixed-size or individually freeable, otherwise a request-count limit becomes a memory limit in disguise.

---

## Strengths

- Every resource a client can hold has a named, documented limit, and most defaults have been unchanged for years.
- An idle HTTP/1.1 connection holds no read buffer; an idle HTTP/2 connection drops its pool.
- Resumable parsers do linear work under any fragmentation.
- Retry and reuse rules are short enough to be read as a specification.
- Changelog, advisories and commit messages state causes, not only symptoms.

## Weaknesses

- Protocol logic cannot be tested without sockets and configuration objects.
- Pool-only freeing couples memory use to connection lifetime.
- Manual pointer relocation and raw-pointer ownership produced use-after-free issues into 2026.
- HTTP/2 to upstreams is not multiplexed, and the pool does not cross workers.
- No Happy Eyeballs, no minimum body rate, no bound on graceful shutdown by default.

## Key design decisions and trade-offs

| Decision                                          | Rationale                                   | Trade-off                                                       |
| ------------------------------------------------- | ------------------------------------------- | --------------------------------------------------------------- |
| Callbacks and explicit phase index                | No stack per connection                     | Control flow is scattered; lifetime errors are easy             |
| Arena per connection, request, stream             | Constant-time allocation, one free          | No reclamation until the owner dies; needs `keepalive_requests` |
| Shared HTTP/2 receive buffer per worker           | Idle connections hold 16 bytes              | Only valid with readiness-based reads                           |
| Connection window at maximum, small stream window | Avoids one stream blocking another          | Memory bound is streams × preread, not a connection budget      |
| Stateless HPACK encoder                           | No table to synchronise, encode at any time | Repeated headers cost bytes in every response                   |
| Ordered insertion into one frame list             | Simple, no separate scheduler state         | Priority acts only on queued frames; insertion is linear        |
| Drop invalid headers by default                   | Protects back ends without breaking clients | Silent data loss                                                |
| Deny list for non-idempotent retries              | Works for the common methods                | Unknown methods are replayed                                    |
| Pool keyed by address                             | The balancer has already chosen the peer    | TLS identity must be separated by configuration                 |
| One stream per upstream HTTP/2 connection         | Reuses the HTTP/1.1 upstream machinery      | Gains the protocol but not multiplexing                         |

## Sources

- Source tree at commit `bf52e2adfa3120b2fcc7dea2fdddd851103249f1`; every link above points into it.
- [Security advisories][adv] with affected version ranges, and `docs/xml/nginx/changes.xml` for the version in which behaviour changed.
- Documentation: [core module][docs-core], [proxy module][docs-proxy], [development guide][docs-dev].
- Commits: [traffic-based flood detection][c-flood], [control-frame limit][c-ctl], [idle-switch limit][c-idle], [`DATA` frame limit][c-data].
- Related pages: [H2O](./h2o.md), [HAProxy](./haproxy.md), [Envoy](./envoy.md), [security](./security.md), [HTTP/1 parsing](./http1-parsing.md), [HPACK](./hpack.md).

<!-- References -->

[repo]: https://github.com/nginx/nginx
[docs-core]: https://nginx.org/en/docs/http/ngx_http_core_module.html
[docs-kar]: https://nginx.org/en/docs/http/ngx_http_core_module.html#keepalive_requests
[docs-proxy]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_next_upstream
[docs-dev]: https://nginx.org/en/docs/dev/development_guide.html
[adv]: https://nginx.org/en/security_advisories.html
[rfc9113-goaway]: https://www.rfc-editor.org/rfc/rfc9113#section-6.8
[c-flood]: https://github.com/nginx/nginx/commit/af0e284b967d0ecff1abcdce6558ed4635e3e757
[c-ctl]: https://github.com/nginx/nginx/commit/8ec4146e1aad3a4fc0b19a024f8ef3516791e30c
[c-idle]: https://github.com/nginx/nginx/commit/60b93594cca9cb5d63f26e724c458ccb380ac540
[c-data]: https://github.com/nginx/nginx/commit/a987f81dd19210bc30b62591db331e31d3d74089
[c-leak]: https://github.com/nginx/nginx/commit/49709f75b262c483550cc826471839f624765ab1
[c-stale]: https://github.com/nginx/nginx/commit/bcd1a01d3bf54fb20de23356df0a23aa16487fd5
[c-unsent]: https://github.com/nginx/nginx/commit/cd12dc4f12489257e851654ec1883cf06fa0b095
[license]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/LICENSE
[nginx-h-l13]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/nginx.h#L13
[ngx-http-request-c-l450-l460]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L450-L460
[ngx-process-cycle-c-l729-l779]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/os/unix/ngx_process_cycle.c#L729-L779
[ngx-event-c-l1330]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event.c#L1330
[ngx-http-core-module-h-l110-l130]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.h#L110-L130
[ngx-http-core-module-c-l893-l913]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L893-L913
[ngx-connection-c-l98-l131]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_connection.c#L98-L131
[ngx-event-c-l1338-l1340]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event.c#L1338-L1340
[ngx-connection-c-l1252-l1258]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_connection.c#L1252-L1258
[ngx-http-v2-c-l3067-l3206]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L3067-L3206
[ngx-http-parse-c-l104-l139]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L104-L139
[ngx-http-parse-c-l966-l971]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L966-L971
[ngx-http-parse-c-l1040-l1065]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L1040-L1065
[changes-xml-l2057]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L2057
[changes-xml-l383]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L383
[ngx-http-parse-c-l1049-l1051]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L1049-L1051
[ngx-http-request-c-l1483-l1492]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L1483-L1492
[ngx-http-core-module-c-l3650-l3651]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3650-L3651
[ngx-http-parse-c-l289-l311]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L289-L311
[ngx-http-request-c-l2057-l2078]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L2057-L2078
[ngx-http-request-c-l2048-l2055]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L2048-L2055
[ngx-http-request-c-l2028-l2033]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L2028-L2033
[ngx-http-request-c-l1867-l1875]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L1867-L1875
[ngx-http-request-c-l1912-l1926]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L1912-L1926
[ngx-http-parse-c-l2259-l2262]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L2259-L2262
[ngx-http-parse-c-l2414-l2458]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_parse.c#L2414-L2458
[ngx-http-upstream-c-l5027-l5064]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_upstream.c#L5027-L5064
[ngx-http-v2-module-c-l306]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_module.c#L306
[ngx-http-v2-c-l223-l232]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L223-L232
[ngx-http-v2-c-l2673-l2699]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L2673-L2699
[ngx-http-v2-h-l18]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.h#L18
[ngx-http-v2-table-c-l200-l298]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_table.c#L200-L298
[ngx-http-v2-table-c-l341-l346]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_table.c#L341-L346
[ngx-http-v2-filter-module-c-l784-l791]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_filter_module.c#L784-L791
[ngx-http-v2-filter-module-c-l740-l745]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_filter_module.c#L740-L745
[ngx-http-v2-c-l274-l283]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L274-L283
[ngx-http-v2-c-l984-l997]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L984-L997
[ngx-http-v2-c-l4217-l4244]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L4217-L4244
[ngx-http-v2-c-l4637-l4673]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L4637-L4673
[ngx-http-v2-h-l190-l195]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.h#L190-L195
[changes-xml-l726]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L726
[ngx-http-v2-h-l242-l262]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.h#L242-L262
[ngx-http-v2-module-c-l380]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_module.c#L380
[changes-xml-l3196]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L3196
[changes-xml-l2019]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L2019
[ngx-http-proxy-v2-module-c-l2193-l2201]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_v2_module.c#L2193-L2201
[ngx-http-proxy-v2-module-c-l203-l213]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_v2_module.c#L203-L213
[ngx-http-proxy-v2-module-c-l2163-l2170]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_v2_module.c#L2163-L2170
[ngx-event-openssl-h-l208]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_openssl.h#L208
[ngx-http-ssl-module-c-l21]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_ssl_module.c#L21
[ngx-event-openssl-c-l406-l412]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_openssl.c#L406-L412
[ngx-event-openssl-h-l214]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_openssl.h#L214
[ngx-event-openssl-c-l3022-l3282]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_openssl.c#L3022-L3282
[ngx-event-openssl-c-l2214-l2222]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_openssl.c#L2214-L2222
[ngx-event-openssl-c-l3532-l3560]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_openssl.c#L3532-L3560
[changes-xml-l2516]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L2516
[ngx-http-upstream-c-l2562-l2569]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_upstream.c#L2562-L2569
[ngx-http-core-module-c-l1390-l1405]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L1390-L1405
[ngx-http-request-c-l3055-l3065]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L3055-L3065
[ngx-http-request-c-l3720-l3848]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L3720-L3848
[ngx-connection-c-l1404-l1458]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_connection.c#L1404-L1458
[nginx-c-l1190]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/nginx.c#L1190
[ngx-cycle-c-l1437-l1451]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_cycle.c#L1437-L1451
[ngx-http-v2-c-l2944-l2969]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L2944-L2969
[ngx-http-upstream-keepalive-module-c-l548-l556]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_upstream_keepalive_module.c#L548-L556
[ngx-http-upstream-keepalive-module-c-l296-l329]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_upstream_keepalive_module.c#L296-L329
[ngx-http-upstream-keepalive-module-c-l229-l249]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_upstream_keepalive_module.c#L229-L249
[ngx-http-upstream-keepalive-module-c-l395-l435]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_upstream_keepalive_module.c#L395-L435
[ngx-http-proxy-module-c-l3849-l3853]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_module.c#L3849-L3853
[ngx-http-proxy-module-c-l3704]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_module.c#L3704
[ngx-http-proxy-module-c-l3740]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_module.c#L3740
[ngx-http-upstream-c-l4720-l4730]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_upstream.c#L4720-L4730
[ngx-http-upstream-c-l4669-l4672]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_upstream.c#L4669-L4672
[ngx-http-proxy-module-c-l3731-l3738]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_proxy_module.c#L3731-L3738
[ngx-palloc-c-l148-l210]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_palloc.c#L148-L210
[ngx-palloc-c-l213-l249]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_palloc.c#L213-L249
[ngx-palloc-c-l277-l294]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_palloc.c#L277-L294
[ngx-palloc-c-l46-l96]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_palloc.c#L46-L96
[ngx-http-request-c-l1649-l1814]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L1649-L1814
[ngx-http-request-c-l1745-l1809]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request.c#L1745-L1809
[ngx-buf-h-l20-l62]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/core/ngx_buf.h#L20-L62
[ngx-http-write-filter-module-c-l213-l221]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_write_filter_module.c#L213-L221
[ngx-event-pipe-c-l224-l301]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/event/ngx_event_pipe.c#L224-L301
[ngx-http-core-module-c-l3628-l3629]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3628-L3629
[ngx-http-core-module-c-l3630-l3631]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3630-L3631
[ngx-http-core-module-c-l3632-l3634]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3632-L3634
[ngx-http-core-module-c-l3643]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3643
[ngx-http-core-module-c-l3933-l3934]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3933-L3934
[ngx-http-core-module-c-l3935-l3937]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3935-L3937
[ngx-http-core-module-c-l3938-l3939]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3938-L3939
[ngx-http-core-module-c-l3979]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3979
[ngx-http-core-module-c-l3988-l3997]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3988-L3997
[ngx-http-core-module-c-l4000-l4003]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L4000-L4003
[ngx-http-v2-module-c-l346-l347]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_module.c#L346-L347
[ngx-http-v2-module-c-l349]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_module.c#L349
[ngx-http-request-body-c-l1266-l1276]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request_body.c#L1266-L1276
[ngx-http-v2-c-l430-l436]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L430-L436
[ngx-http-v2-filter-module-c-l1340-l1356]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_filter_module.c#L1340-L1356
[ngx-http-v2-c-l4935-l4940]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L4935-L4940
[ngx-http-v2-c-l1279-l1285]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L1279-L1285
[ngx-http-v2-c-l1362-l1366]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L1362-L1366
[ngx-http-v2-c-l1533-l1538]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L1533-L1538
[ngx-http-v2-c-l1748-l1757]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L1748-L1757
[ngx-http-v2-c-l1934-l1993]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L1934-L1993
[changes-xml-l3046]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L3046
[ngx-http-v2-c-l2568]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L2568
[changes-xml-l1419]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L1419
[changes-xml-l243]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/docs/xml/nginx/changes.xml#L243
[ngx-os-h-l58]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/os/unix/ngx_os.h#L58
[ngx-http-core-module-c-l3959-l3960]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3959-L3960
[ngx-linux-sendfile-chain-c-l209-l219]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/os/unix/ngx_linux_sendfile_chain.c#L209-L219
[ngx-http-write-filter-module-c-l335-l337]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_write_filter_module.c#L335-L337
[ngx-http-v2-filter-module-c-l1291-l1321]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_filter_module.c#L1291-L1321
[ngx-http-request-body-c-l1162-l1183]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request_body.c#L1162-L1183
