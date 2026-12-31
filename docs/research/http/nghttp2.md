# nghttp2 (C)

The reference [sans-I/O](./concepts.md#sans-io) HTTP/2 library: a session object that turns input bytes into callbacks and queued intentions into output bytes, and never touches a socket.

| Field                | Value                                                                                                                    |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Language             | C (library); the bundled tools are C++                                                                                   |
| License              | [MIT][ng-license]                                                                                                        |
| Repository           | [nghttp2/nghttp2][repo]                                                                                                  |
| Reviewed revision    | `4d0725b62fd4c1b9d950340a5e469a8ffb44a671` (December 29, 2026); latest release `v1.72.0` ([2026-12-21][rel172])          |
| Category             | Protocol library: HTTP/2 framing, HPACK, stream state, send scheduling, HTTP message validation                          |
| HTTP/1.1             | None                                                                                                                     |
| TLS                  | None; ALPN helper functions only                                                                                         |
| I/O model            | None. Caller feeds bytes with `nghttp2_session_mem_recv2` and drains them with `nghttp2_session_mem_send2`               |
| Memory               | `malloc`-shaped hooks per session; per-stream and per-frame heap objects                                                 |
| Library size         | 25,210 lines of `.c` under `lib/` (6,377 of them generated Huffman tables)                                               |
| Related in this tree | [curl](./curl.md), [Envoy](./envoy.md), [HPACK](./hpack.md), [sans-I/O designs](./sans-io.md), [security](./security.md) |

---

## Overview

### What it solves

HTTP/2 is a stateful binary protocol whose correctness depends on ordering: HPACK state must advance in wire order, flow control must be charged for frames that are thrown away, a `RST_STREAM` must not overtake the `HEADERS` it cancels. `nghttp2` packages that state machine so that a program that already has an event loop, a TLS stack and buffers can add HTTP/2 without giving any of them up. curl drives it through a [connection filter][c-h2], so the library is exercised by a client; the project's own `nghttpx` proxy and `h2load` exercise the server and load-generator sides.

For `sparkles:http` it is useful twice: as a candidate dependency, and as a design template whose patches since 2012 show which decisions held.

### Design philosophy

The programmers' guide opens with the decision that defines the library ([guide][ng-guide-io]):

> _"The most notable point in nghttp2 library architecture is it does not perform any I/O. nghttp2 only performs HTTP/2 protocol stuff based on input byte strings."_

The guide gives the cost in the same passage: the application author "has to write more code to write complete application using nghttp2". It argues that the cost is not real for serious programs, because they need HTTP/1 as well, and HTTP/1 is theirs to provide.

Three rules follow from the model:

1. **One session, one thread at a time.** There is no locking. A session belongs to a connection, and a connection belongs to one loop ([guide][ng-guide-thread]).
2. **No re-entrancy.** Calling a send or receive function from a callback "will lead to the crash" ([guide][ng-guide-reent]). A callback may only _submit_ work, which is queued.
3. **Submission is not transmission.** `nghttp2_submit_*` puts an item on a queue. The item is serialized when the caller next drains output, and it may be dropped at that point if its stream has died.

---

## How it works

A caller creates a session with a table of callbacks, submits a `SETTINGS` frame, then alternates two calls:

```c
// input: bytes from the transport
nghttp2_ssize used = nghttp2_session_mem_recv2(session, in, inlen);

// output: bytes to the transport, until it returns 0
const uint8_t *data;
nghttp2_ssize n = nghttp2_session_mem_send2(session, &data);
```

| Concept          | Type or function                                   | Role                                                                                  |
| ---------------- | -------------------------------------------------- | ------------------------------------------------------------------------------------- |
| Session          | `nghttp2_session` (opaque)                         | One connection: settings, HPACK contexts, stream map, queues, rate limiters           |
| Input            | `nghttp2_session_mem_recv2`                        | Consumes a byte slice, fires callbacks, returns the number of bytes used              |
| Output           | `nghttp2_session_mem_send2`                        | Returns a pointer to serialized bytes, valid until the next call ([header][ng-send2]) |
| Callbacks        | `nghttp2_session_callbacks`                        | Frame begin/end, header field, data chunk, stream close, frame sent/not sent, errors  |
| Body source      | `nghttp2_data_provider2`                           | Pull callback; may return `NGHTTP2_ERR_DEFERRED` to park the stream                   |
| Zero-copy body   | `NGHTTP2_DATA_FLAG_NO_COPY` + `send_data_callback` | Library emits the 9-byte header; application writes the payload itself                |
| Allocator        | `nghttp2_mem`                                      | `malloc`, `free`, `calloc`, `realloc` plus a user pointer ([struct][ng-mem])          |
| Liveness         | `nghttp2_session_want_read` / `_want_write`        | Both zero means the session is finished and the transport may be closed               |
| Standalone HPACK | `nghttp2_hd_deflater` / `nghttp2_hd_inflater`      | The same codec without a session                                                      |

The inbound side is a resumable state machine with 19 states ([enum][ng-ibstates]), from `NGHTTP2_IB_READ_CLIENT_MAGIC` to `NGHTTP2_IB_READ_EXTENSION_PAYLOAD`. Any state can run out of input and resume on the next call, so input may be split at any byte. Four of the states exist only to _ignore_ bytes while keeping the connection consistent (`IGN_HEADER_BLOCK`, `IGN_PAYLOAD`, `IGN_CONTINUATION`, `IGN_DATA`), and `IGN_ALL` swallows everything after the session has decided to terminate.

---

## 1. Architecture & I/O boundary

The core is sans-I/O in the strict sense: bytes in, bytes out, no file descriptors. It is _not_ sans-time, which matters for a design that tests under virtual time. Two rate limiters read `CLOCK_MONOTONIC` from inside the session ([`nghttp2_time.c`][ng-time]), when a glitch is recorded ([call][ng-glitch-fn]) and when a stream is reset ([call][ng-reset-fn]). There is no hook to replace the clock. A second hidden input is the hash seed for the stream map: it comes from an optional `rand_callback`, and otherwise from the clock ([seed][ng-seed]).

There are two interfaces for bytes. `nghttp2_session_send` and `nghttp2_session_recv` call the application back to do the I/O; `mem_send2` and `mem_recv2` take and return slices. The guide recommends the slice versions when in doubt, for input because it "is simpler, and could be faster since it avoids calling callback function" ([guide][ng-guide-mem]). The slice versions are also the ones that fit a completion loop.

Two properties of the output call are easy to miss:

- It returns _one_ span at a time and "may produce very small byte string" ([note][ng-send2]). With `TCP_NODELAY` set, a naive write per span produces a packet per frame. Gathering is the caller's job.
- The span aliases session memory and is invalidated by the next call. An owned-buffer completion API must copy it before submitting the operation.

Returning from input processing early is explicit: a callback may return `NGHTTP2_ERR_PAUSE`, and `mem_recv2` then returns the count consumed so far. This is a control-flow device for the caller, not flow control; the peer keeps sending.

## 2. HTTP/1.1 parsing & framing

Not applicable, by design. The library starts at the HTTP/2 connection preface, and the guide tells the application to bring its own HTTP/1 stack. The one trace of HTTP/1.1 is `nghttp2_session_upgrade2`, which seeds stream 1 after an `h2c` upgrade.

## 3. HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

### Outbound queues

Outbound items live in three queues plus eight priority queues ([pop order][ng-pop]):

| Order | Queue         | Holds                                                         | Gate                                           |
| ----- | ------------- | ------------------------------------------------------------- | ---------------------------------------------- |
| 1     | `ob_urgent`   | `PING`, `SETTINGS`                                            | none                                           |
| 2     | `ob_reg`      | other control frames, trailers, `RST_STREAM`, `WINDOW_UPDATE` | none                                           |
| 3     | `ob_syn`      | `HEADERS` that open a stream                                  | peer's `MAX_CONCURRENT_STREAMS`                |
| 4     | `sched[0..7]` | streams with `DATA` ready, one heap per urgency               | connection send window > 0, plus stream window |

The gate on `ob_syn` makes the concurrency limit a _scheduling_ matter: a client may submit any number of requests, and the surplus waits inside the session. The price is that an over-committed session hides queueing from a pool that would rather open a second connection.

A `HEADERS` frame can be cancelled between submission and serialization. Until `v1.72.0` that path had a defect class of its own: the header block had already been compressed, so the encoder's dynamic table held entries that the peer would never learn. The repair evicts the whole table and signals a table size of 0 followed by the real size ([comment and fix][ng-hpack-cancel], [release notes][rel172]). The rule to take from it is that _HPACK encoding must be the last fallible step before bytes are committed to the wire_.

### Scheduling

The RFC 7540 dependency tree is gone. `nghttp2_session_change_stream_priority` and `nghttp2_session_create_idle_stream` remain in the ABI as functions that ignore their arguments and return 0 ([stubs][ng-prio-stubs]). What is left is the [RFC 9218][rfc9218] scheme:

- Eight urgency levels, strictly ordered. Each has a binary heap keyed by `(cycle, seq)` ([compare][ng-less]).
- Within a level, a non-incremental stream keeps its position until it finishes, so responses go out in order.
- An incremental stream has the length of its last write added to its `cycle` after each frame, and sinks in the heap ([reschedule][ng-resched]). This is byte-fair round robin in a few lines.
- On a client session every stream is marked incremental when it is opened ([open][ng-open]), so uploads share the connection.

curl's advisory for a use-after-free in _its own_ stream-dependency tree ([CVE-2026-10536][cve-10536]) is a second reason not to carry the old tree.

### Flow control

[Flow control](./concepts.md#flow-control) has two modes.

**Automatic** (the default): receiving bytes counts as consuming them. A `WINDOW_UPDATE` is queued when received-but-unacknowledged bytes reach half the local window ([rule][ng-half]). It keeps the peer sending but provides no [backpressure](./concepts.md#backpressure).

**Manual**: with `nghttp2_option_set_no_auto_window_update`, nothing is credited until the application calls `nghttp2_session_consume` ([docs][ng-noauto], [code][ng-consume]). Separate `_consume_connection` and `_consume_stream` calls let a program release connection credit while holding a stream back. This is what an owned-buffer design needs, and it is the mode curl uses.

The accounting order is worth copying. On a `DATA` header, the connection window is charged _before_ the stream is looked up, and the function returns early only after that ([code][ng-dwin]). `DATA` for an unknown or closed stream therefore still costs connection credit, as [RFC 9113 §6.9][rfc9113-69] requires. The charge happens on the frame header, not when the payload arrives, so padding is counted too. The application can also shrink a window at runtime; the library records the difference in `recv_reduction` and withholds future credit until the debt is paid.

### HPACK

The encoder's policy is a short fixed function ([policy][ng-index]):

- `:path`, `age`, `content-length`, `etag`, `if-modified-since`, `if-none-match`, `location` and `set-cookie` are never added to the table, because they rarely repeat.
- An entry larger than three quarters of the table is not added, because it would evict nearly everything.
- `authorization`, and `cookie` values shorter than 20 bytes, are sent as never-indexed ([never-index][ng-never]). The comment cites Firefox as the source of the criterion. `proxy-authorization` is _not_ on this list; a caller has to set `NGHTTP2_NV_FLAG_NO_INDEX` for it and for any other secret.

The table is a ring buffer with a 128-bucket hash index over it. The decoder is a resumable state machine that emits one field at a time. Huffman decoding uses a 12-bit table that yields up to two symbols per lookup, with a separate long-code table and a nibble automaton for inputs under 8 bytes ([decoder][ng-huff]). Strings are reference-counted buffers, and the result of validating a name or value is cached as flag bits, so an indexed field is validated once rather than on every use. See [HPACK](./hpack.md) for a comparison across implementations.

### Message validation

The library checks the HTTP mapping as well as the framing, unless told otherwise. The stance is asymmetric ([comment][ng-strict]):

> _"We are strict for pseudo header field. One bad character should lead to fail. OTOH, we should be a bit forgiving for regular headers, since existing public internet has so much illegal headers floating around and if we kill the stream because of this, we may disrupt many web sites and/or libraries. So we become conservative here, and just ignore those illegal regular headers."_

Hop-by-hop fields such as `connection` and a `te` value other than `trailers` are errors; so is a second `content-length` ([response rules][ng-resp]). The sum of `DATA` lengths is checked against `content-length` on every chunk and again at end of stream ([check][ng-cl]), a check that protects any proxy that later writes HTTP/1.1. A `:status` of 101 is rejected. The validators are exported as `nghttp2_check_header_name`, `_header_value_rfc9113`, `_method`, `_path` and `_authority` ([API][ng-check]), so an HTTP/1.1 stack can reuse the same rules.

## 4. TLS & ALPN

Not applicable beyond helper functions that scan an [ALPN](./concepts.md#alpn) list. The library cannot see the TLS version or cipher suite, so the requirements of [RFC 9113 §9.2][rfc9113-92] are the application's responsibility, as is the check that a coalesced connection covers a second authority.

## 5. Connection lifecycle (pool, DNS/Happy Eyeballs, timeouts, retries, graceful shutdown)

Pooling, name resolution and timeouts are outside the library. What it contributes is the information a retry policy needs:

- A stream refused by `GOAWAY` is closed locally with `NGHTTP2_REFUSED_STREAM` when its identifier is above `last_stream_id` ([code][ng-goaway]). A client sees the same code whether the server reset the stream or announced that it never looked at it. Both mean the request [may be retried](./concepts.md#replay-and-retry) regardless of method.
- `HEADERS` that are still queued when the connection starts to close are reported the same way.
- [Graceful shutdown](./concepts.md#graceful-shutdown) of a server is two calls: `nghttp2_submit_shutdown_notice` sends `GOAWAY` with the largest stream identifier, and a second `GOAWAY` with the real one follows a round trip later.
- `want_read` and `want_write` both returning 0 is the termination signal. The guide warns that it does not know about bytes the application has copied out but not yet written.

There is no idle timeout, no ping timer and no settings-acknowledgement timer. The caller has to notice that a peer never acknowledged `SETTINGS`.

## 6. Memory, buffers & backpressure

Every session carries an allocator table, and all library allocations go through it ([struct][ng-mem]). The hook is `malloc`-shaped: `free` receives no size, and there is no per-stream arena. The library allocates one object per stream ([open][ng-open]), one per outbound item, copies of submitted header arrays (unless `NO_COPY` flags are set), and reference-counted buffers for table entries. Outbound frames are built in chunks of 16 KiB payload plus a frame header.

What this means for an allocation-bounded design:

- A D binding can supply a per-connection arena or a counting allocator and get a hard cap, with allocation failure returned as `NGHTTP2_ERR_NOMEM`. The library is tested for that path (below).
- It cannot get _no_ allocation per stream or per frame. Those allocations are part of the data structures.

Backpressure in the outbound direction is a pull: the library asks the body source for up to one frame of data, and only when flow control permits it to be sent. A source with nothing ready returns `NGHTTP2_ERR_DEFERRED` and is resumed by an explicit call. Data is therefore never buffered in the session ahead of the window.

## 7. Limits & hardening

| Limit                                     | Default                      | Scope and consequence                                                                    | Source               |
| ----------------------------------------- | ---------------------------- | ---------------------------------------------------------------------------------------- | -------------------- |
| `NGHTTP2_DEFAULT_MAX_OBQ_FLOOD_ITEM`      | 1,000                        | Queued `PING`/`SETTINGS` acknowledgements; exceeding it is fatal (`NGHTTP2_ERR_FLOODED`) | [header][ng-limits]  |
| Stream reset limiter                      | burst 1,000, 33 per second   | **Server sessions only**; terminates with `INTERNAL_ERROR`                               | [header][ng-limits]  |
| Glitch limiter                            | burst 10,000, 330 per second | Both roles; terminates with `ENHANCE_YOUR_CALM`                                          | [header][ng-limits]  |
| `NGHTTP2_DEFAULT_MAX_CONTINUATIONS`       | 8                            | `CONTINUATION` frames per header block; exceeding it is fatal                            | [header][ng-limits]  |
| `NGHTTP2_DEFAULT_MAX_OUTBOUND_QUEUE_SIZE` | 5,000                        | All queued frames except `DATA` attached to streams; checked after each receive call     | [header][ng-limits]  |
| `NGHTTP2_DEFAULT_MAX_SETTINGS`            | 32                           | Entries per `SETTINGS` frame                                                             | [header][ng-maxset]  |
| `max_header_list_size`                    | `UINT32_MAX`                 | **Effectively unlimited** unless the application advertises a value                      | [init][ng-hls]       |
| Assumed peer `MAX_CONCURRENT_STREAMS`     | 100 until `SETTINGS` arrives | Prevents a burst of streams the peer will refuse                                         | [init][ng-init]      |
| Local `MAX_CONCURRENT_STREAMS`            | `0xFFFFFFFF`                 | **Unlimited** unless the application sets it                                             | [header][ng-limits]  |
| Outgoing header block                     | 65,536 bytes                 | Submission fails                                                                         | [frame.h][ng-hdrlen] |
| One name/value pair                       | 65,536 bytes                 | `NGHTTP2_HD_MAX_NV`; there is no limit on the _number_ of fields                         | [hd.h][ng-hdmax]     |
| Reserved (pushed) streams                 | 200                          | Refused beyond that                                                                      | [header][ng-limits]  |

The limiters are one-second-resolution token buckets in about fifty lines ([code][ng-rl]); a clock that goes backwards is treated as one tick, not as an error. The term _glitch_ covers cheap protocol misuse that is legal or survivable one instance at a time: empty or padding-only `DATA` frames, ignored header fields, refused `HEADERS`, oversized header lists. Twenty-eight call sites feed the one counter. Haproxy uses the same word for the same idea; see [HAProxy](./haproxy.md).

The advisories show the order in which the limits were learnt:

| Advisory                        | Fixed in                       | Missing control                                                             |
| ------------------------------- | ------------------------------ | --------------------------------------------------------------------------- |
| [CVE-2020-11080][ghsa-settings] | 1.41.0 (June 2020)             | Entries per `SETTINGS` frame                                                |
| [CVE-2023-44487][ghsa-rapid]    | 1.57.0 (October 2023)          | Rate of stream resets                                                       |
| [CVE-2023-35945][ghsa-leak]     | 1.55.1 (advisory October 2023) | Release of `HEADERS` that can no longer be sent, for example after `GOAWAY` |
| [CVE-2024-28182][ghsa-cont]     | 1.61.0 (April 2024)            | `CONTINUATION` frames per header block, including on a stream already reset |
| [CVE-2026-27135][ghsa-assert]   | 1.68.1 (March 2026)            | State check after `terminate_session` is called from inside a callback      |

The last one deserves attention. The library stopped _acting_ on input after termination, but kept parsing the rest of the buffer in some states, and a malformed frame then reached an `assert`. It is a consequence of callbacks that can change the state of the machine that is calling them.

A client that uses the library should set `SETTINGS_MAX_HEADER_LIST_SIZE` and count the fields in its header callback.

## 8. Performance techniques

- **Parse in place.** `mem_recv2` hands `DATA` payload slices of the caller's input buffer straight to the callback; nothing is copied on the receive path for bodies.
- **Validated-once header strings.** Flags on the reference-counted buffer skip re-validation of indexed fields.
- **Token lookup.** Known header names map to small integers at decode time, so later checks are a `switch`.
- **Two symbols per Huffman lookup** with a bit reservoir, rather than a byte-at-a-time automaton.
- **Robin-hood hashing for the stream map**, seeded per session ([map][ng-map]), instead of a tree or chained table.
- **Payload pass-through** with `NO_COPY`: the library produces the 9-byte frame header and the application writes header and payload in one gather operation ([flag][ng-nocopy]).

The structural limits on speed are the per-field callback, the per-frame heap item and output in small spans. The library publishes `h2load` for measuring servers; this page quotes no figures because none were reproduced here.

### Testing

The unit suite runs under `munit`. A separate binary, `failmalloc`, fails each allocation in turn through the `nghttp2_mem` hooks and checks for leaks ([source][ng-failmalloc]). The fuzz targets are written for OSS-Fuzz, and part of the seed corpus was recorded from `h2spec` runs ([README][ng-fuzz]). Both techniques fall out of the architecture: a sans-I/O core with an injectable allocator can be tested exhaustively without a network.

---

## 9. Lessons for `sparkles:http`

1. **Copy the boundary.** `recv(bytes)` and `poll-output` as plain calls, one owner, no re-entrancy, submission separate from serialization. It has lasted, and it maps directly onto fibers that own a connection.
2. **Replace callbacks with returned events.** The re-entrancy rule, `ERR_PAUSE`, `ERR_TEMPORAL_CALLBACK_FAILURE` and [CVE-2026-27135][ghsa-assert] all exist because the application runs _inside_ the state machine. A pull interface that returns one event at a time (`headers`, `data`, `reset`, `goaway`) removes the category, and an event is an `Expected`-friendly value.
3. **Pass time in.** `recv(bytes, now)` and an explicit `nextDeadline()`. nghttp2's hidden clock would make rate-limit tests under `TestClock` impossible. The same goes for the hash seed.
4. **Write output into the caller's owned buffer.** `poll(sink)` that fills a buffer until it is full avoids both the copy out of session memory and the packet per frame.
5. **Encode headers at commit.** Run HPACK only when the frame is certain to be sent. If that cannot be guaranteed, keep nghttp2's fallback: evict the table and signal the size change.
6. **Adopt manual flow control as the only mode**, with separate stream and connection credit, connection credit charged from the frame header, and `DATA` for dead streams charged too.
7. **Adopt the scheduler as is.** Eight heaps and `cycle += bytes_written` implement [RFC 9218][rfc9218] fairness with a bounded amount of state.
8. **Ship the hardening table on day one, and complete it for clients**: acknowledgement cap, reset rate in _both_ roles, glitch bucket, `CONTINUATION` cap, `SETTINGS` entries, total outbound queue, plus a finite default header-list size and field count.
9. **Never-index `proxy-authorization`** along with `authorization`, `cookie` and `set-cookie`, and let callers mark any field.

### Bind or write?

| Question                 | Binding to nghttp2                                                                            | Writing the codec in D                                         |
| ------------------------ | --------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| Time to a correct client | Short. Framing, HPACK, validation and scheduling arrive tested and fuzzed                     | Long. HPACK, the state machine and the tests come first        |
| `@nogc nothrow`          | Satisfied: C functions; `extern(C) nothrow @nogc` callbacks                                   | Satisfied by construction                                      |
| `@safe`                  | Every call and callback is a `@trusted` seam over raw pointers with documented-only lifetimes | The core can be `@safe`                                        |
| Allocation bound         | A cap through `nghttp2_mem`, but not zero allocations per stream or frame                     | Slots and buffers can be sized at connect time                 |
| Virtual-time tests       | Not possible for the limiters without patching                                                | `now` is a parameter                                           |
| Owned-buffer sends       | A copy out of session memory for each span, except `NO_COPY` bodies                           | Serialize into the send buffer                                 |
| Errors                   | Integer codes, partly delivered through callbacks                                             | `Expected` with typed errors                                   |
| Security fixes           | Upstream finds and fixes them; the project must ship them                                     | Ours to find; the advisory list above is the minimum test plan |
| Portability and build    | One more C library on every platform, including Android and Windows                           | None                                                           |
| Client-side limits       | Reset limiter absent; header size unlimited by default                                        | Chosen                                                         |

The evidence favours writing the codec, with nghttp2 kept as the **differential oracle**: the public `nghttp2_hd_*` functions decode and encode HPACK without a session, and a sans-I/O session can be the other end of an in-memory test connection. That buys most of the assurance of binding without its interface. The case for binding instead is schedule: it would give a working HTTP/2 client while the D core is being built, behind the same event interface.

---

## Strengths

- A clean, long-lived sans-I/O boundary with an explicit threading and re-entrancy contract.
- Correct handling of the unglamorous cases: ignored header blocks still update HPACK state, dead-stream `DATA` still costs connection window.
- A scheduler that is small, fair and matches the current RFC.
- Hardening counters that are cheap and mostly on by default.
- An allocator hook that is used, tested and sufficient for a hard memory cap.

## Weaknesses

- Callbacks run inside the state machine, which has produced at least one advisory and many usage rules.
- Reads the clock internally, so time-dependent behaviour cannot be simulated.
- Client defaults leave received header size and stream resets unlimited.
- Per-stream and per-frame heap objects; output in small spans that the caller has to coalesce.
- Deprecated entry points accumulate: `ssize_t` variants, no-op priority functions, two generations of data provider.
- Deadlines (settings acknowledgement, idle, ping) are left out without being signposted as the caller's duty.

## Key design decisions and trade-offs

| Decision                                 | Rationale                                                               | Trade-off                                                                            |
| ---------------------------------------- | ----------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| No I/O in the library                    | Fits any event loop and TLS stack                                       | Application writes the pump, the gathering and all timers                            |
| Callbacks for every event                | No intermediate storage; header fields and data are delivered as parsed | Re-entrancy rules; state can change under the parser                                 |
| Queue on submit, serialize on drain      | Priorities and window limits apply at the last moment                   | Work can be cancelled after submission; encoder state has to survive that            |
| Internal monotonic clock                 | No extra parameter in the API                                           | Not deterministic; hard to test                                                      |
| Drop the RFC 7540 tree, keep the symbols | Removes complexity and an attack surface without breaking the ABI       | Callers that set priorities get silence                                              |
| Ignore invalid regular header fields     | Interoperates with sloppy servers                                       | A field can disappear without the application noticing unless it installs a callback |
| One glitch counter for all minor misuse  | One mechanism covers future variants                                    | Coarse: the limit has to be high enough for the noisiest legitimate behaviour        |
| Opaque structs and additive options      | Stable ABI for a system library                                         | Setters and versioned functions multiply                                             |

---

## Sources

- [Programmers' guide][ng-guide-io] and the [public header][ng-header]
- [`lib/nghttp2_session.c`][ng-session]: session state machine, queues, flow control, hardening
- [`lib/nghttp2_hd.c`][ng-hd] and [`lib/nghttp2_hd_huffman.c`][ng-huff]: HPACK
- [`lib/nghttp2_http.c`][ng-http]: HTTP message validation
- [Security advisories][advisories]
- [RFC 9113][rfc9113], [RFC 9218][rfc9218], [RFC 7541][rfc7541]
- Related: [curl](./curl.md), [Envoy](./envoy.md), [HAProxy](./haproxy.md), [HPACK](./hpack.md), [conformance suites](./conformance-suites.md)

<!-- References -->

[repo]: https://github.com/nghttp2/nghttp2
[rel172]: https://github.com/nghttp2/nghttp2/releases/tag/v1.72.0
[advisories]: https://github.com/nghttp2/nghttp2/security/advisories
[ghsa-assert]: https://github.com/nghttp2/nghttp2/security/advisories/GHSA-6933-cjhr-5qg6
[ghsa-cont]: https://github.com/nghttp2/nghttp2/security/advisories/GHSA-x6x3-gv8h-m57q
[ghsa-leak]: https://github.com/nghttp2/nghttp2/security/advisories/GHSA-6pcr-v3hg-752p
[ghsa-rapid]: https://github.com/nghttp2/nghttp2/security/advisories/GHSA-vx74-f528-fxqg
[ghsa-settings]: https://github.com/nghttp2/nghttp2/security/advisories/GHSA-q5wr-xfw9-q7xr
[cve-10536]: https://curl.se/docs/CVE-2026-10536.html
[rfc9113]: https://www.rfc-editor.org/rfc/rfc9113
[rfc9113-69]: https://www.rfc-editor.org/rfc/rfc9113#section-6.9
[rfc9113-92]: https://www.rfc-editor.org/rfc/rfc9113#section-9.2
[rfc9218]: https://www.rfc-editor.org/rfc/rfc9218
[rfc7541]: https://www.rfc-editor.org/rfc/rfc7541
[c-h2]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c
[ng-license]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/COPYING
[ng-guide-io]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/doc/programmers-guide.rst#L4-L28
[ng-guide-thread]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/doc/programmers-guide.rst#L36-L40
[ng-guide-mem]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/doc/programmers-guide.rst#L42-L58
[ng-guide-reent]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/doc/programmers-guide.rst#L92-L96
[ng-header]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h
[ng-send2]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L3560-L3587
[ng-mem]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L2933-L2955
[ng-noauto]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L2990-L3002
[ng-nocopy]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L1540-L1578
[ng-check]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L5950-L6025
[ng-maxset]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L266
[ng-ibstates]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.h#L116-L138
[ng-limits]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.h#L81-L114
[ng-session]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c
[ng-time]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_time.c#L45-L62
[ng-glitch-fn]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L3505-L3517
[ng-reset-fn]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L4295-L4309
[ng-seed]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L626-L632
[ng-pop]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L2362-L2396
[ng-hpack-cancel]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L3012-L3028
[ng-prio-stubs]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L8424-L8443
[ng-less]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L428-L441
[ng-resched]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L1004-L1024
[ng-open]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L1252-L1284
[ng-half]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_helper.c#L255-L259
[ng-consume]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L8300-L8376
[ng-dwin]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L5674-L5708
[ng-goaway]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L2460-L2479
[ng-hls]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L485
[ng-init]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L502-L513
[ng-hdrlen]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_frame.h#L55-L58
[ng-hdmax]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.h#L42-L45
[ng-hd]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c
[ng-index]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1364-L1378
[ng-never]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd.c#L1401-L1409
[ng-huff]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_hd_huffman.c#L111-L310
[ng-http]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_http.c
[ng-strict]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_http.c#L506-L512
[ng-resp]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_http.c#L388-L450
[ng-cl]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_http.c#L626-L649
[ng-rl]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_ratelim.c#L28-L77
[ng-map]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_map.c#L77-L175
[ng-failmalloc]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/tests/failmalloc_test.c
[ng-fuzz]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/fuzz/README.rst
