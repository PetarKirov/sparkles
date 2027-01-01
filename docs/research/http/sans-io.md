# Sans-I/O protocol engines

Eight libraries that separate HTTP (or its neighbours TLS and QUIC) from the socket, compared by one question: which API shape fits a completion loop where the kernel owns the buffer while an operation is pending?

**Last reviewed:** December 30, 2026

| Library                | Language | Protocol    | Reviewed revision                                              | Shape                                                      |
| ---------------------- | -------- | ----------- | -------------------------------------------------------------- | ---------------------------------------------------------- |
| [h11]                  | Python   | HTTP/1.1    | `db194cfc436a6f803cc5f0640029f5453d025f0e` (December 15, 2026) | pull one event; `send` returns bytes                       |
| [h2]                   | Python   | HTTP/2      | `adca23cd3d479ee724ba2cb069d3efff5d4b5ad4` (December 28, 2026) | bytes in, list of events out; hidden output buffer         |
| [httpun]               | OCaml    | HTTP/1.1    | `37fdcd8fd09dc851acbf224c4ec1cb8681942f04` (November 29, 2024) | next read operation, next write operation                  |
| [Mint]                 | Elixir   | HTTP/1.1, 2 | `390748cc6ba5b0154dcef8e63339fd78f3618f5a` (December 28, 2026) | immutable connection value; not sans-I/O                   |
| [Warp][wai]            | Haskell  | HTTP/1.1, 2 | `5fe9ec58b7f985bbac26d8c79adc17f114c2ab60` (December 29, 2026) | blocking style on green threads; not sans-I/O              |
| [rustls]               | Rust     | TLS         | `2ca1df77470bf62c3ea8232de57baabf5a99e7c1` (`0.24.0-dev.4`)    | caller lends both buffers; pull plaintext slices           |
| [quinn-proto]          | Rust     | QUIC        | `72f03d46210409be84d57368461779e8e5e80e9a` (December 22, 2026) | `handle_*` in, `poll_*` out, time as a parameter           |
| [Bun `http1`][bun-lib] | Rust     | HTTP/1.1    | `eb0b80c9f7029945e9587a05bdaf62cca6cfbf98`                     | visitor whose receiver is consumed; returns why it stopped |

`llhttp`, the callback-driven C parser, belongs to the same family and has its own section in [javascript.md](./javascript.md#llhttp-a-generated-state-machine). The concept itself is defined in [concepts](./concepts.md#sans-io).

---

## Overview

### What it solves

A protocol implementation that reads its own socket belongs to one I/O model. The manifesto of the approach defines the alternative as one "defined entirely in terms of synchronous functions returning synchronous results, and that does not block or wait for any form of I/O" ([sans-io.readthedocs.io][sansio-doc]). Two properties follow, and both matter to `sparkles:http`:

- **The same engine serves a real ring and a simulated one.** Tests push bytes in and compare bytes out, one byte at a time if they wish.
- **The space of failures shrinks.** Inside the engine nothing blocks, so nothing times out or is cancelled halfway.

### Design philosophy

The libraries differ mainly in how far they carry the idea. h11 states the target in its README: it "contains no IO code whatsoever. This means you can hook h11 up to your favorite network API" ([README][h11-readme]). quinn-proto goes one step further and excludes the clock:

> quinn-proto contains a fully deterministic implementation of QUIC protocol logic. It contains no networking code and does not get any relevant timestamps from the operating system. — [`quinn-proto/src/lib.rs`][quinn-lib]

h11 and h2 have no notion of time at all, which leaves slow-peer defence to whoever drives them. That omission is one of the differences that decide the recommendation below.

---

## How it works

### h11

One `Connection` object tracks **both** peers. Each side has a state, and the same table drives them whichever role the program plays: "this file does not know about what role we're playing … This ensures that we don't cheat and apply different rules to local and remote parties" ([`_state.py`][h11-rules]).

Event-triggered transitions for the client side ([table][h11-table]):

| State                   | Event → next state                                     |
| ----------------------- | ------------------------------------------------------ |
| `IDLE`                  | `Request` → `SEND_BODY`; `ConnectionClosed` → `CLOSED` |
| `SEND_BODY`             | `Data` → `SEND_BODY`; `EndOfMessage` → `DONE`          |
| `DONE`, `MUST_CLOSE`    | `ConnectionClosed` → `CLOSED`                          |
| `CLOSED`                | `ConnectionClosed` → `CLOSED`                          |
| `MIGHT_SWITCH_PROTOCOL` | none                                                   |
| `SWITCHED_PROTOCOL`     | none                                                   |
| `ERROR`                 | none                                                   |

And for the server side, which also sees the client's request:

| State                        | Event → next state                                                                                                                                                                            |
| ---------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `IDLE`                       | client's `Request` → `SEND_RESPONSE`; `Response` → `SEND_BODY`; `ConnectionClosed` → `CLOSED`                                                                                                 |
| `SEND_RESPONSE`              | `InformationalResponse` → `SEND_RESPONSE`; `Response` → `SEND_BODY`; `InformationalResponse` accepting an upgrade → `SWITCHED_PROTOCOL`; `Response` accepting `CONNECT` → `SWITCHED_PROTOCOL` |
| `SEND_BODY`                  | `Data` → `SEND_BODY`; `EndOfMessage` → `DONE`                                                                                                                                                 |
| `DONE`, `MUST_CLOSE`         | `ConnectionClosed` → `CLOSED`                                                                                                                                                                 |
| `CLOSED`                     | `ConnectionClosed` → `CLOSED`                                                                                                                                                                 |
| `SWITCHED_PROTOCOL`, `ERROR` | none                                                                                                                                                                                          |

`IDLE` accepts a `Response` directly because a server may answer `400` to something that never became a request.

A second table fires on the **pair** of states ([state-triggered rules][h11-joint]):

| (client, server)                               | Effect                       |
| ---------------------------------------------- | ---------------------------- |
| (`MIGHT_SWITCH_PROTOCOL`, `SWITCHED_PROTOCOL`) | client → `SWITCHED_PROTOCOL` |
| (`CLOSED`, `DONE`), (`CLOSED`, `IDLE`)         | server → `MUST_CLOSE`        |
| (`ERROR`, `DONE`)                              | server → `MUST_CLOSE`        |
| (`DONE`, `CLOSED`), (`IDLE`, `CLOSED`)         | client → `MUST_CLOSE`        |
| (`DONE`, `ERROR`)                              | client → `MUST_CLOSE`        |

Three rules live in code beside the table, and everything is applied repeatedly until nothing changes ([`_fire_state_triggered_transitions`][h11-fixpoint]):

1. While an upgrade or `CONNECT` proposal is pending, a client in `DONE` becomes `MIGHT_SWITCH_PROTOCOL`.
2. When no proposal is pending any more, `MIGHT_SWITCH_PROTOCOL` returns to `DONE`.
3. If keep-alive is off, either side in `DONE` becomes `MUST_CLOSE`.

`start_next_cycle` succeeds only from (`DONE`, `DONE`) and resets both to `IDLE` ([source][h11-next]). "May this connection go back to the pool?" is therefore one comparison, not a set of flags. Any violation moves only the offending side to `ERROR`, so a server that received garbage can still send its `400`.

The caller's loop has three outcomes per pull: an event, `NEED_DATA` (read more), or `PAUSED` (do not read; finish this cycle first) ([`_extract_next_receive_event`][h11-extract]). `PAUSED` is what makes [pipelining](./concepts.md#persistent-connections-and-pipelining) safe: bytes of the next request stay in the buffer until the current exchange is over.

### h2

`receive_data(bytes)` consumes everything it is given, buffers what is incomplete and returns a list of events. Bytes to send accumulate in an internal buffer that the caller drains with `data_to_send` ([`receive_data`][h2-recv], [`data_to_send`][h2-out]). The hidden buffer exists because receiving can cause sending: a `PING` is answered inside `receive_data` ([source][h2-ping]). The sans-I/O document recommends exactly this whenever "the protocol implementation sometimes automatically responds to the peer without user input" ([guide][sansio-doc]).

[Flow control](./concepts.md#flow-control) is split in two. The library validates and accounts, but returns credit only when the application calls `acknowledge_received_data` ([source][h2-ack]). An update frame is emitted once half the window has been processed, or when the window is empty and more than 1024 bytes (or a quarter of a smaller window) have been ([algorithm][h2-window]).

On an error the library first queues a `GOAWAY` and then raises. The caller must still send what is pending ([source][h2-recv]).

### httpun

httpun is a fork of `http/af`. It asks the caller to run two loops, one per direction, and tells each loop what to do next ([`Server_connection`][httpun-api]):

```ocaml
val next_read_operation  : t -> [ `Read | `Yield | `Close ]
val read                 : t -> Bigstringaf.t -> off:int -> len:int -> int
val yield_reader         : t -> (unit -> unit) -> unit

val next_write_operation : t -> [ `Write of Bigstringaf.t IOVec.t list | `Yield | `Close of int ]
val report_write_result  : t -> [ `Ok of int | `Closed ] -> unit
val yield_writer         : t -> (unit -> unit) -> unit
```

Three details carry over:

- **`read` returns how many bytes it consumed.** The runtime keeps the rest and presents it again, extended, on the next call. The engine holds no copy of partial input.
- **`Write` returns a list of segments**, some from an internal buffer and some pointing at application memory ([`schedule_chunk`][httpun-chunk]). `report_write_result` says how far a write got, so a short write needs no special case.
- **`Yield` is backpressure in the type.** The reader returns `Yield` while the application is not ready for more body ([source][httpun-yield]), and registers one callback to be woken.

The price is a state product. Four functions (`next_read`, `final_read`, `next_write`, `final_write`) call into one another, and long comments explain why a request may not be dequeued from one of them ([source][httpun-final]).

### Mint

Mint calls itself a "process-less" client: the connection is an immutable value, and every call returns a new one ([`Mint.HTTP`][mint-doc]). `stream(conn, message)` takes a socket message and returns responses, or `:unknown` for a message that belongs to somebody else. The socket is a field of the value and `request/5` writes to it, so this is not sans-I/O; it shares only the caller-owned event loop.

Two consequences are instructive. The caller must store the returned connection even when the call fails, since the error tuple carries one. And I/O hidden inside a "pure" function eventually bites: answering a `PING` inside `stream/2` performed a blocking send that ignored the caller's timeout ([CVE-2026-143856][mint-ping]).

Mint has no pool on purpose: "it's hard to write a general purpose HTTP connection pool that fits all use cases" ([architecture][mint-pool]).

### Warp

Warp is the counter-example: a fast server that is not sans-I/O. One green thread serves one connection in straight-line code, and the runtime turns blocking calls into readiness waits ([chapter on Warp][warp-posa]). `sparkles:event-horizon` has the same model in its fibers, so Warp's techniques transfer directly; they are listed under [performance techniques](#performance-techniques).

### rustls

rustls 0.23 had two APIs, "buffered" and "unbuffered". Version 0.24 removes the second "because the main API now lets you own the buffers" ([porting guide][rustls-porting]). The reviewed tree is a development version of that release.

- **Input**: `read_tls(input, tls)` borrows the caller's receive buffer through `TlsInputBuffer`: a mutable slice plus `discard(n)`. Decryption happens in place. The contract is worth copying: "the contents of this buffer must not be altered except to add new bytes at the end" ([trait][rustls-input]).
- **Plaintext**: `next_payload` yields slices borrowed from that same buffer until it returns nothing, "at which point the input buffer no longer contains any complete messages and should be refilled" ([source][rustls-next]).
- **Output**: handshake bytes, alerts and records are appended to a `Vec<u8>` that the caller supplies. It must be sent "even if a call fails, because it can contain an alert" ([guide][rustls-porting]).
- **After the handshake** the connection can be split into a sender and a receiver. The receiver's state is a value consumed by each step: `ReadMore`, `FlushSender`, `Available` or `CloseNotify` ([`ReceiveTrafficState`][rustls-state]).

`FlushSender` deserves attention. It is how a receive path says "I produced output for the other half" without owning the socket.

### quinn-proto

The application feeds inputs and drains outputs ([`Connection`][quinn-poll]):

| Direction | Call                           | Meaning                                                            |
| --------- | ------------------------------ | ------------------------------------------------------------------ |
| in        | `handle_event(event)`          | a datagram arrived; it carries its own timestamp                   |
| in        | `handle_timeout(now)`          | the deadline passed; spurious calls are harmless                   |
| out       | `poll_transmit(now, max, buf)` | write packets into the caller's `buf`, return destination and size |
| out       | `poll_timeout()`               | the next deadline, or none                                         |
| out       | `poll()`                       | the next application event, or none                                |
| out       | `poll_endpoint_events()`       | messages for the object that owns several connections              |

The documentation of each `poll_*` lists the calls after which it must be polled again. The test suite runs a client and a server against a simulated link with its own clock and latency ([`Pair`][quinn-pair]).

### Bun's `http1`

The newest of the group describes itself as "HTTP/1.1 framing without I/O" and forbids `unsafe` ([`lib.rs`][bun-lib]). The parser drives a visitor whose methods consume the connection and return it, or return nothing if it no longer exists ([`Connection`][bun-conn]):

```rust
pub trait Connection: Sized {
    fn parser(&mut self) -> &mut RequestParser;
    fn on_request(self, request: &Request<'_>) -> Option<Self>;
    fn on_body(self, data: &[u8], is_last: bool) -> Option<Self>;
}
```

This turns a well-known callback bug, the handler that destroys the parser, into a type error. The result says why the parser stopped and where: `Consumed`, `Stopped { consumed }` (an upgrade: the rest is not HTTP), `Parked { consumed }` (the next pipelined request must wait) or `Failed`.

---

## Architecture & I/O boundary

"Sans-I/O" hides four separate choices.

| Choice            | Options seen                                                                                                                                 |
| ----------------- | -------------------------------------------------------------------------------------------------------------------------------------------- |
| Who keeps input   | engine copies all (h11, h2, Mint); engine copies only a partial head (Bun); caller keeps all (httpun, rustls)                                |
| How output leaves | returned per call (h11); hidden buffer drained later (h2); segment list with acknowledgement (httpun); caller's buffer (rustls, quinn-proto) |
| Who drives        | caller pulls (h11, rustls, quinn-proto, httpun); engine calls back (llhttp, Bun); a batch per read (h2, Mint)                                |
| Where time lives  | nowhere (h11, h2, httpun); passed in (quinn-proto); in the runtime (Warp)                                                                    |

### What a completion loop changes

With readiness, the program owns the receive buffer at all times and `recv` copies into it on demand. With completions, `sparkles:event-horizon` moves a `Buf` into the operation and gets it back in a `BufResult` whether the operation succeeded or not. The type is move-only because "the kernel may hold the pointer" ([`buffer.d`][eh-buf], [`io.d`][eh-bufresult]). That gives four tests for an API shape:

1. **Borrowed views must be finished with before the next receive.** An engine that keeps slices into the receive buffer prevents it from being submitted again. An engine that returns "consumed N" does not.
2. **Output must hold still until the completion arrives.** The bytes given to `send` belong to the kernel for a while. The engine cannot append to the same region, so it needs either a second buffer or a segment list that is acknowledged.
3. **A send can complete short, or be cancelled.** The engine must learn how much went out, not assume that returned bytes were sent.
4. **Events and buffers must be bounded per turn.** One 16 KiB read can contain over 1,800 nine-byte frames. A list-of-events API allocates for each; a pull API can stop.

By these tests:

- **Event pull** (h11, rustls) passes 1 and 4 if events borrow from the input and are dead after the next call. h11's own version fails 2 and 3: `send` assumes the bytes leave.
- **Callbacks** (llhttp) pass 1 and are fast, but invert control. In a fiber runtime a callback that suspends keeps the parser's stack frame alive in the middle of a mutation; the re-entrancy bugs in [javascript.md](./javascript.md#limits-hardening) come from there.
- **Next operation** (httpun) passes all four, at the cost of two loops and a wake-up path that must never be missed.
- **`handle`/`poll`** (quinn-proto) passes all four and adds time. It suits multiplexed protocols, where output is not tied to the call that caused it.
- **Consuming visitor** (Bun) passes 1 and 4 and removes the lifetime bug. D has no direct equivalent of `self -> Option<Self>` without move-only types, which `Buf` shows are workable.

### Precedent in this repository

- **`sparkles:dbus`** is already split this way. `messageLength(bytes)` returns 0 for "not yet", `size_t.max` for "never", or the length ([`message.d`][dbus-len]). `Reader` is a cursor that "never allocates and never throws"; a malformed value sets a sticky `failed` flag that the caller tests once ([`wire.d`][dbus-reader]). The connection does its own `recv`, copies each message out of the receive buffer and moves leftovers to the front (`takeMessage` in [`connection.d`][dbus-take]). The frame-length function fits HTTP/2 framing almost unchanged; its three-way return should become an enum.
- **`sparkles:event-horizon` stream sources** push. `StreamSink.onBytes` receives a slice "valid only during the call" ([`StreamSink`][eh-ingest]), and a turn delivers at most a fixed budget, beyond which bytes stay in their buffers and eventually throttle the producer. That is test 4 solved at the transport level.
- **`sparkles:http`** today parses a whole head per call and answers `incomplete` otherwise, borrowing the caller's bytes ([`message.d`][http-msg]). The [baseline](./sparkles-baseline.md) page covers it.

---

## HTTP/1.1 parsing & framing

### Partial input

Every library meets the same case: a line that arrives a few bytes at a time. Naive re-parsing is quadratic in the head size.

| Library | Approach                                                                                                                                                 |
| ------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| h11     | buffer everything; remember how far the search for the line end got ([source][h11-buf])                                                                  |
| httpun  | the parser is a suspended continuation; a `commit` after each header line lets earlier bytes go ([source][httpun-partial])                               |
| Mint    | since 1.12.0, append without parsing while the new data has no line feed ([source][mint-pending]); before that, quadratic ([CVE-2026-134902][mint-quad]) |
| Warp    | a list of finished lines plus an accumulator for the open one ([`push`][warp-push])                                                                      |
| Bun     | remembers which character class the open line ends in and only checks that new bytes belong to it ([`Run`][bun-run])                                     |
| llhttp  | byte-level state machine, no buffer at all ([javascript.md](./javascript.md#llhttp-a-generated-state-machine))                                           |

h11's variant is the simplest that is linear. Its README claims "all the parsing algorithms remain linear-time even in the face of pathological input like slowloris" ([README][h11-linear]).

### Framing decisions

| Input                              | h11                                        | httpun                                      | Warp                                                                     |
| ---------------------------------- | ------------------------------------------ | ------------------------------------------- | ------------------------------------------------------------------------ |
| Transfer coding and content length | chunked wins ([source][h11-framing])       | chunked wins                                | refused ([source][warp-framing])                                         |
| Transfer coding other than chunked | refused                                    | last field must equal `chunked`             | refused                                                                  |
| Repeated equal lengths             | accepted once                              | accepted once, compared as strings          | accepted                                                                 |
| Chunk terminator                   | compared since 0.16.0 ([source][h11-crlf]) | compared                                    | compared                                                                 |
| Chunk extensions                   | parsed and dropped                         | cause a parse error ([source][httpun-body]) | dropped after `;`, size line capped at 1024 bytes ([source][warp-chunk]) |

Mint once accepted a leading `+` in a length ([CVE-2026-49753][mint-plus]). A protocol needs its own digits-only reader.

h11 looked for a two-byte terminator after each chunk but did not compare it until 0.16.0, which allowed smuggling behind a proxy with the opposite bug ([CVE-2025-43859][h11-adv]). The advisory text names 0.15.0 as the fixed version; the changelog places the fix in 0.16.0 ([changes][h11-changes]).

Warp's 2026 changelog shows a mature server closing the entire list within a few releases: coding lists, length digits, field-name tokens, bare CR and chunk syntax in 3.4.17, and `Host` in 3.4.19 ([ChangeLog][warp-log]). Release 3.5.1 adds the rule that ties them together: after refusing a request, close, "so what follows a malformed chunked body is not read as the next request" ([ChangeLog][warp-log-close]).

---

## HTTP/2

| Aspect              | h2                                                                 | Mint                                                                                              |
| ------------------- | ------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------- |
| Header continuation | at most 64 frames ([source][h2-cont])                              | bounded by bytes, derived from the header list limit ([doc][mint-hdrbound])                       |
| State after error   | connection unusable; `GOAWAY` queued                               | error returned beside the new connection value                                                    |
| Receive credit      | explicit call by the application                                   | automatic by default; `:manual` returns it only through `refill_window/3` ([source][mint-credit]) |
| Closed streams      | last 65,536 remembered in a size-limited map ([source][h2-closed]) | not checked for this page                                                                         |

Mint's [CVE-2026-92103][mint-frame] shows why a frame length is checked as soon as the frame header is there.

The library's own position on validation is that "h2 provides best effort sanity checks, but ultimately the calling code is responsible" ([CVE-2026-71554][h2-host], duplicate `Host`). Every caller then has to know the list. For `sparkles:http` the engine should own it.

---

## TLS & ALPN

h11, h2 and httpun do not know about TLS; Mint and Warp delegate it to their platform's library. The interface that matters is the one between a TLS engine and an HTTP engine, and rustls shows the cheapest form:

- ciphertext arrives in the caller's buffer and is decrypted in place;
- plaintext slices point into that buffer, so the HTTP parser reads them without a copy;
- the HTTP serializer's segments are encrypted into the caller's output buffer.

On that path the only copy of payload is the encryption itself. rustls also accepts plaintext as several slices in one call (`OutboundPlain`, see [`write`][rustls-write]), so a frame header and its payload can share one record.

[ALPN](./concepts.md#alpn) is a fact available after the handshake, which is when the caller chooses between the HTTP/1.1 and HTTP/2 engines. The candidates for D are in [tls.md](./tls.md).

---

## Connection lifecycle

- **Reuse is a state, not a flag.** h11 permits it only from (`DONE`, `DONE`). Early responses, `Connection: close` and errors all fall out of the same table.
- **HTTP/1.0 is never kept alive** in h11: "We simplify life by simply not supporting keep-alive with HTTP/1.0 peers" ([source][h11-keepalive]).
- **Surplus bytes poison a client connection.** Mint returns an error when data remains after the last expected response, since it "would otherwise be delivered as the response to whichever request is issued next" ([source][mint-surplus]). Node reaches the same goal by a different route, see [javascript.md](./javascript.md#the-margin-is-not-enough).
- **Drain or close.** Warp reads at most 8192 leftover body bytes to keep a connection, otherwise closes ([source][warp-flush]).
- **Yield before the next `recv`.** After a response, Warp yields to other threads because an immediate `recv` "is likely to fail and cause the IO manager to do some work" ([source][warp-yield]). With a multishot receive the question disappears.
- **Deadlines need a rule for whose turn it is.** Warp's watchdog distinguishes a stalled write, a body the application is waiting for, a running handler (no limit) and an idle connection ([`Watchdog.hs`][warp-watchdog]). That order is a good specification for the driver around a sans-I/O engine.

---

## Memory, buffers & backpressure

**Zero copy means different things.**

| Library     | Receive                                                                                                            | Send                                                                                                                                                   |
| ----------- | ------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| h11         | one copy into its buffer, one out per event                                                                        | `send_with_data_passthrough` returns a list containing the caller's own object, enough for `sendfile` ([source][h11-passthrough], [doc][h11-sendfile]) |
| h2          | one copy in, one per frame body                                                                                    | one copy into the output buffer                                                                                                                        |
| httpun      | parser reads the caller's buffer; body bytes are copied when handed over (`take_bigstring`, [source][httpun-copy]) | application memory in the segment list                                                                                                                 |
| Warp        | header lines are slices of the receive buffer                                                                      | head composed straight into the connection's write buffer ([source][warp-compose])                                                                     |
| rustls      | in place                                                                                                           | encrypts into the caller's vector                                                                                                                      |
| quinn-proto | takes ownership of the datagram                                                                                    | writes into the caller's buffer                                                                                                                        |

**Borrowing has a hidden cost: retention.** A slice keeps its whole backing buffer alive. In Mint, a 65-byte `CONTINUATION` fragment held on to the entire socket read while only its own bytes counted against the limit ([CVE-2026-140329][mint-retain]); the fix copies it, with a comment explaining why ([source][mint-copy]). httpun's authors attribute a performance regression to their copy, so neither choice is free. The rule that satisfies both: **borrow within a call, copy anything that must outlive it, and charge what is retained rather than what is visible.**

**Backpressure** has three forms: do not call `next_event` (h11), return `Yield` (httpun), or withhold credit (h2, quinn-proto). Only the first two exist for HTTP/1.1, and both reduce to not submitting the next receive.

---

## Limits & hardening

| Limit                                | h11                                         | h2                                         | Mint                                                     | Warp                                        |
| ------------------------------------ | ------------------------------------------- | ------------------------------------------ | -------------------------------------------------------- | ------------------------------------------- |
| Head size                            | 16 KiB incomplete event ([source][h11-max]) | 64 KiB header list ([source][h2-defaults]) | 256 KiB header list ([H1][mint-h1max], [H2][mint-h2max]) | 50 KiB ([source][warp-defaults])            |
| Concurrent streams                   | n/a                                         | 100 ([source][h2-settings])                | peer's setting                                           | in the `http2` package                      |
| Idle or stalled peer                 | none                                        | none                                       | caller's timeout                                         | 30 s                                        |
| Bytes that reset the slow-peer timer | n/a                                         | n/a                                        | n/a                                                      | 2048 per receive ([source][warp-slowloris]) |

httpun has a 4 KiB read buffer by default ([config][httpun-config]). rustls stops buffering input at 64 kB in its own `VecInput` ([source][rustls-vec]) and tolerates at most 32 consecutive empty records ([source][rustls-empty]).

### What the 2026 advisories teach

Mint published 21 advisories in 2026, and [Bandit][bandit-list], an Elixir server, 28. Both are written in a memory-safe language by careful maintainers, so what remains is the list of mistakes a parser author makes anyway:

| Mistake                                          | Instances                                                                                                                                                                                                                           |
| ------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| A bound that some element escapes                | status line, chunk extensions and size digits ([CVE-2026-82728][mint-escape]); cookies from the HPACK index ([CVE-2026-91043][mint-cookie]); interim responses resetting the budget ([CVE-2026-144881][mint-1xx])                   |
| A bound in one unit, a cost in another           | zero-length `CONTINUATION` passes a byte cap ([CVE-2026-59246][mint-zero]); 49 KB of cookie crumbs become 183 MB ([CVE-2026-109584][bandit-cookie]); one-byte chunks turn 48 MB into about 500 MB ([CVE-2026-111101][bandit-chunk]) |
| Checking after buffering                         | frame length ([CVE-2026-92103][mint-frame], [CVE-2026-42788][bandit-frame])                                                                                                                                                         |
| Quadratic work on partial input                  | lines ([CVE-2026-134902][mint-quad]); chunk sizes ([CVE-2026-82729][mint-chunkquad])                                                                                                                                                |
| General-purpose number parsing                   | signs in lengths ([CVE-2026-49753][mint-plus]) and chunk sizes ([CVE-2026-59249][mint-chunksign])                                                                                                                                   |
| A deadline that any byte resets                  | `WINDOW_UPDATE` trickle ([CVE-2026-105659][bandit-trickle])                                                                                                                                                                         |
| Rolling back state the peer has already advanced | an exception discards the connection value, including the HPACK table ([CVE-2026-111103][bandit-rollback])                                                                                                                          |

The last one concerns API shape. When state is a value returned by a function, throwing loses the update. In D, with `Expected` as the return type and the engine mutated in place, HPACK must be decoded fully even for a stream that is about to be refused; see [hpack.md](./hpack.md).

---

## Performance techniques

Warp's chapter in _The Performance of Open Source Applications_ is old but specific ([text][warp-posa]). The measured claims are the authors' and were not reproduced here.

- **Scan for line ends, then slice.** The header block is split with a `memchr`-class search and never copied.
- **Send head and file in one packet.** `writev` for the head plus `sendfile` for the body produced two packets; `send` with `MSG_MORE` made "the throughput at least 100 times faster according to our throughput benchmark". The current code has the same idea for memory bodies: compute the exact head length, compose the head into the write buffer, and run the body builder right behind it ([source][warp-compose]).
- **Cache the `Date` string** and refresh it from a background action rather than per request ([`Date.hs`][warp-date]).
- **Fewer system calls**: `accept4` instead of `accept` and two `fcntl` calls.
- **One timeout manager** with an active/inactive flag per connection. Marking progress is "essentially just a memory write".
- **Size the receive buffer for one full frame.** Warp uses 16,393 bytes, that is 16 KiB plus the 9-byte frame header, so a full HTTP/2 frame fits in one buffer ([source][warp-pool], [ChangeLog][warp-log-frame]).

From the others: writing into the caller's buffer lets rustls avoid clearing and copying in the encryption path ([guide][rustls-porting]), and quinn-proto can place several datagrams in one buffer for segmentation offload ([`poll_transmit`][quinn-transmit]).

---

## Lessons for `sparkles:http`

These are proposals drawn from the comparison.

1. **Two engines, two shapes.** HTTP/1.1 is a cycle, so use event pull with borrowed slices. HTTP/2 multiplexes, so use `handle`/`poll`. Do not force one interface on both; unify them above, at the level of [semantics](./concepts.md#semantics-versus-wire-format).
2. **Input: lend a slice, get back a status and a consumed count.** The driver keeps the `Buf`. If the remainder is a partial head, the driver appends the next receive behind it; if it is body data, everything was consumed and the buffer can be submitted again.
3. **Make the head buffer the only place where the engine demands contiguity.** Remember the search position between calls so that the scan is linear.
4. **Output: a fixed-size list of segments plus `onSent(n)`.** Heads, frame headers and control frames go into an engine-owned block; bodies stay in application memory. A block is frozen while its send is in flight.
5. **Bound the control-frame output,** and let `wantRead` be false while that block is full.
6. **Pass time in.** `nextDeadline()` and `onTimeout(now)` make the slow-peer rules testable with `TestClock`. Follow Warp's four cases for which deadline applies.
7. **Copy h11's two-sided table literally** for HTTP/1.1, with a test that enumerates every (state, event) pair. Keep-alive and pooling then ask one question.
8. **Include `PAUSED`.** "I have bytes but you may not read them yet" is different from "I need bytes".
9. **Return stop reasons with offsets,** as Bun does, so an upgrade or a parked pipelined request hands over the exact remainder.
10. **Refuse, then close.** No resynchronization after a framing error.
11. **Validate in the engine**, not in the documentation for callers.
12. **Test by re-chunking.** Any input must produce the same events for every split, including one byte at a time, and the work done should be asserted linear.

---

## Strengths

- One implementation serves real sockets, simulated ones and fuzzers.
- Protocol states become visible values that can be enumerated in tests (h11, rustls).
- Caller-owned buffers (httpun, rustls, quinn-proto) compose with registered buffers and with TLS in place.
- Without I/O there is no re-entrancy, unless the engine calls back.

## Weaknesses

- The driver is where the remaining bugs go: deadlines and draining after errors.
- Borrowed slices trade copies for retention and need lifetime checking. In D, `scope` and `return scope` cover part of this.
- A sans-I/O engine alone is not a client: redirects, pools, [Happy Eyeballs](./concepts.md#happy-eyeballs) and retries sit outside it.

## Key design decisions and trade-offs

| Decision                            | Who            | Benefit                                     | Cost                                                      |
| ----------------------------------- | -------------- | ------------------------------------------- | --------------------------------------------------------- |
| Track both peers with one table     | h11            | reuse and error recovery follow from states | an extra state machine per connection                     |
| Copy input on arrival               | h11, h2, Mint  | simplest lifetime rules                     | a copy per byte                                           |
| Leave input with the caller         | httpun, rustls | no copy; no hidden buffer                   | caller must present the remainder again                   |
| Hidden output buffer                | h2             | automatic replies need no API               | one more call for the driver                              |
| Acknowledge writes                  | httpun         | short writes and cancellation are ordinary  | one more call that must not be forgotten                  |
| Time as a parameter                 | quinn-proto    | deterministic tests                         | a second source of wake-ups for the driver                |
| Immutable connection value          | Mint           | trivially testable, storable anywhere       | allocation; state lost when an exception skips the return |
| Threads instead of an engine        | Warp           | straight-line code                          | tied to one runtime; tests need sockets or fakes          |
| Remove the second, "unbuffered" API | rustls 0.24    | one code path                               | breaking change for every user                            |

## Comparison of API shapes

Rated for a completion loop with owned buffers. "Bound" means that the shape itself, not a caller's discipline, limits memory per call.

| Shape                                  | Example     | Input owner                      | Output owner                  | Partial input                  | Zero-copy body       | Bound                | Fit                                                             |
| -------------------------------------- | ----------- | -------------------------------- | ----------------------------- | ------------------------------ | -------------------- | -------------------- | --------------------------------------------------------------- |
| Event pull over an internal buffer     | h11         | engine (copied)                  | returned bytes, assumed sent  | retained, search offset        | send only            | yes, one event       | good for HTTP/1.1 once events borrow and sends are acknowledged |
| Event batch with an output buffer      | h2, Mint    | engine (copied)                  | engine, drained by the caller | retained                       | no                   | no                   | a list allocated per read                                       |
| Next operation                         | httpun      | caller; engine reports consumed  | engine segments, acknowledged | caller presents it again       | send; receive copies | yes                  | good; two loops and wake-ups to get right                       |
| `handle` and `poll` with explicit time | quinn-proto | moved in                         | caller's buffer               | n/a (datagrams)                | partly               | yes, per transmit    | best for HTTP/2                                                 |
| Lent buffers, pulled slices            | rustls 0.24 | caller, mutated in place         | caller's growable vector      | stays in the caller's buffer   | receive              | input yes, output no | best receive path; output needs a capacity limit                |
| Callbacks                              | llhttp      | caller, borrowed during the call | n/a                           | parser state only, spans split | receive              | yes                  | fast; re-entrancy and suspension are hazards                    |
| Consuming visitor with a stop reason   | Bun         | caller; partial head copied      | n/a                           | head copied, class remembered  | receive              | yes                  | good; needs move-only receivers in D                            |
| Blocking calls on fibers               | Warp        | connection                       | connection                    | accumulator on the stack       | receive slices       | depends on the code  | natural above the engine, not a substitute for it               |

Combined, the proposal for `sparkles:http` is the receive half of rustls, the send half of httpun, h11's state table for HTTP/1.1 and quinn-proto's outer interface for HTTP/2, driven by fibers in Warp's style.

## Sources

<!-- References -->

[h11]: https://github.com/python-hyper/h11
[h2]: https://github.com/python-hyper/h2
[httpun]: https://github.com/anmonteiro/httpun
[Mint]: https://github.com/elixir-mint/mint
[wai]: https://github.com/yesodweb/wai
[rustls]: https://github.com/rustls/rustls
[quinn-proto]: https://github.com/quinn-rs/quinn
[bun-lib]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/lib.rs#L1-L12
[sansio-doc]: https://sans-io.readthedocs.io/how-to-sans-io.html
[h11-readme]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/README.rst#L19-L23
[h11-linear]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/README.rst#L126-L134
[h11-rules]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_state.py#L5-L12
[h11-table]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_state.py#L196-L227
[h11-joint]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_state.py#L233-L246
[h11-fixpoint]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_state.py#L316-L354
[h11-next]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_state.py#L356-L365
[h11-extract]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_connection.py#L410-L436
[h11-framing]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_connection.py#L126-L135
[h11-keepalive]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_connection.py#L72-L90
[h11-max]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_connection.py#L59-L69
[h11-passthrough]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_connection.py#L544-L551
[h11-sendfile]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/docs/source/api.rst#L985-L1007
[h11-buf]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_receivebuffer.py#L87-L135
[h11-crlf]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_readers.py#L162-L172
[h11-adv]: https://github.com/python-hyper/h11/security/advisories/GHSA-vqfr-h8mv-ghfj
[h11-changes]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/docs/source/changes.rst#L1-L40
[h2-recv]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L1642-L1677
[h2-out]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L1539-L1560
[h2-ping]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L2073-L2096
[h2-ack]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L1486-L1537
[h2-window]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/windows.py#L93-L134
[h2-cont]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/frame_buffer.py#L20-L28
[h2-closed]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L484-L489
[h2-defaults]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L411-L415
[h2-settings]: https://github.com/python-hyper/h2/blob/adca23cd3d479ee724ba2cb069d3efff5d4b5ad4/src/h2/connection.py#L436-L454
[h2-host]: https://github.com/python-hyper/h2/security/advisories/GHSA-6hr6-w5qg-qmwg
[httpun-api]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/httpun.mli#L304-L348
[httpun-chunk]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/serialize.ml#L119-L131
[httpun-yield]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/server_connection.ml#L246-L265
[httpun-final]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/server_connection.ml#L267-L295
[httpun-partial]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/parse.ml#L316-L360
[httpun-body]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/parse.ml#L178-L195
[httpun-copy]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/parse.ml#L151-L159
[httpun-config]: https://github.com/anmonteiro/httpun/blob/37fdcd8fd09dc851acbf224c4ec1cb8681942f04/lib/config.ml#L9-L15
[mint-doc]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http.ex#L1-L30
[mint-pool]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/pages/Architecture.md#L9-L11
[mint-pending]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http1.ex#L599-L619
[mint-surplus]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http1.ex#L1168-L1172
[mint-copy]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http2.ex#L3323-L3330
[mint-credit]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http2.ex#L224-L227
[mint-hdrbound]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http2.ex#L324-L336
[mint-h1max]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http1.ex#L33
[mint-h2max]: https://github.com/elixir-mint/mint/blob/390748cc6ba5b0154dcef8e63339fd78f3618f5a/lib/mint/http2.ex#L167
[mint-ping]: https://github.com/elixir-mint/mint/security/advisories/GHSA-vw3q-mhhx-gfrp
[mint-quad]: https://github.com/elixir-mint/mint/security/advisories/GHSA-jcq9-7987-wwqq
[mint-plus]: https://github.com/elixir-mint/mint/security/advisories/GHSA-mjqx-c6f6-7rc2
[mint-frame]: https://github.com/elixir-mint/mint/security/advisories/GHSA-q95c-ccq6-j5j6
[mint-retain]: https://github.com/elixir-mint/mint/security/advisories/GHSA-3c5g-5rm7-34j5
[mint-escape]: https://github.com/elixir-mint/mint/security/advisories/GHSA-g83f-2j6r-q6m4
[mint-cookie]: https://github.com/elixir-mint/mint/security/advisories/GHSA-9x8p-qrf4-jq7g
[mint-1xx]: https://github.com/elixir-mint/mint/security/advisories/GHSA-qvvf-x7rf-h74h
[mint-zero]: https://github.com/elixir-mint/mint/security/advisories/GHSA-8pf6-g464-h6h9
[mint-chunkquad]: https://github.com/elixir-mint/mint/security/advisories/GHSA-7p8w-j234-7qc8
[mint-chunksign]: https://github.com/elixir-mint/mint/security/advisories/GHSA-x3x7-96vm-6h2w
[bandit-list]: https://github.com/mtrudel/bandit/security/advisories
[bandit-cookie]: https://github.com/mtrudel/bandit/security/advisories/GHSA-7gfj-7gvq-3xqj
[bandit-chunk]: https://github.com/mtrudel/bandit/security/advisories/GHSA-jwh3-j29h-qfmw
[bandit-frame]: https://github.com/mtrudel/bandit/security/advisories/GHSA-q6v9-r226-v65f
[bandit-trickle]: https://github.com/mtrudel/bandit/security/advisories/GHSA-69m6-wcv4-rwcf
[bandit-rollback]: https://github.com/mtrudel/bandit/security/advisories/GHSA-2238-pgfc-w82m
[warp-posa]: https://aosabook.org/en/posa/warp.html
[warp-push]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Request.hs#L303-L396
[warp-framing]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Request.hs#L212-L237
[warp-chunk]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Conduit.hs#L82-L89
[warp-log]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/ChangeLog.md#L69-L127
[warp-log-close]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/ChangeLog.md#L3-L7
[warp-log-frame]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/ChangeLog.md#L42-L44
[warp-flush]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/HTTP1.hs#L258-L278
[warp-yield]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/HTTP1.hs#L239-L247
[warp-slowloris]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/HTTP1.hs#L51-L56
[warp-watchdog]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Watchdog.hs#L3-L23
[warp-compose]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Response.hs#L285-L316
[warp-defaults]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Settings.hs#L344-L379
[warp-date]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Date.hs#L28-L38
[warp-pool]: https://github.com/yesodweb/wai/blob/5fe9ec58b7f985bbac26d8c79adc17f114c2ab60/warp/Network/Wai/Handler/Warp/Run.hs#L85-L90
[rustls-porting]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/manual/porting.rs#L7-L27
[rustls-input]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/conn/receive.rs#L1118-L1154
[rustls-next]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/conn/mod.rs#L406-L436
[rustls-state]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/conn/split.rs#L403-L420
[rustls-write]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/conn/mod.rs#L126-L154
[rustls-vec]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/conn/receive.rs#L957-L963
[rustls-empty]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/conn/receive.rs#L1156-L1158
[quinn-lib]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/lib.rs#L1-L8
[quinn-poll]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/mod.rs#L387-L425
[quinn-transmit]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/mod.rs#L459-L479
[quinn-pair]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/tests/util.rs#L28-L44
[bun-conn]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/request/mod.rs#L35-L54
[bun-run]: https://github.com/oven-sh/bun/blob/eb0b80c9f7029945e9587a05bdaf62cca6cfbf98/src/http1/response.rs#L130-L146
[eh-buf]: ../../../libs/event-horizon/src/sparkles/event_horizon/buffer.d
[eh-bufresult]: ../../../libs/event-horizon/src/sparkles/event_horizon/io.d
[eh-ingest]: ../../../libs/event-horizon/src/sparkles/event_horizon/stream_ingest.d
[dbus-len]: ../../../libs/dbus/src/sparkles/dbus/message.d
[dbus-reader]: ../../../libs/dbus/src/sparkles/dbus/wire.d
[dbus-take]: ../../../libs/dbus/src/sparkles/dbus/connection.d
[http-msg]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d
