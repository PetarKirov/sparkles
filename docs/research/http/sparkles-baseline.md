# Sparkles Baseline

What `sparkles:http` and the libraries under it can do today, which parts a real client and server can keep, and what has to change first.

| Field           | Value                                                                                                                                                                                                 |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Revision        | [`64eedfcd`][tree]                                                                                                                                                                                    |
| Read            | [`libs/http`][http] in full; from [`event-horizon`][eh] the net, live, I/O, schedule, scope, clock, pool and testing modules; from [`base`][base] the buffer, sync, pool, text and `Expected` modules |
| Run             | [`baseline-probe.d`](./baseline-probe.d), [Http11Probe](./conformance-suites.md#http11probe-against-three-servers), the [measurements](./measurements/index.md)                                       |
| Companion pages | [Kernel I/O](./kernel-io.md), [name resolution](./name-resolution.md), [TLS](./tls.md), [conformance suites](./conformance-suites.md)                                                                 |

**Last reviewed:** December 30, 2026

---

## Summary

- **`sparkles:http` is a demonstration.** Two modules, 543 lines, written to show the event loop off. It has a request parser and a Linux-only server. There is no client, no response parser, no HTTP/2, no TLS and no name resolution.
- **The parser cannot be kept.** It decides 40 of 48 probe heads differently from the RFC, 28 of them against a MUST. Its shape (borrowed slices, whole-head re-parse, one flat struct) is also not the shape the evidence recommends.
- **Nothing depends on it** except its own example. The interface can change freely.
- **The layers below are strong in the right places**: owned buffers, structured cancellation, virtual time, bounded buffers, `@nogc` locks. They lack about ten socket features, and the network test double cannot yet express the failures that matter most.
- **Real users are waiting.** Four programs in the repository make HTTPS requests through libcurl, `ci` in three places.

---

## `sparkles:http` today

### The message module

[`parseRequest`][parse] is a pure function over a byte slice, `@safe pure nothrow @nogc`. That much is right.

| Property              | Today                                                                                                          | Consequence                                                                                        |
| --------------------- | -------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| `Transfer-Encoding`   | [Never read][semantics]                                                                                        | A chunked body is taken for the next request: [request smuggling](./concepts.md#request-smuggling) |
| `Content-Length`      | An unreadable value [counts as zero][semantics]; trailing garbage is ignored; the first of several fields wins | The same                                                                                           |
| Names, values, target | [Not validated][header-line]                                                                                   | A bare LF inside a value reaches the application                                                   |
| Unknown method        | Becomes [`Method.unknown`][methods]; the text is kept                                                          | Acceptable                                                                                         |
| Partial input         | [Searched from the start][head-end] on every call                                                              | Quadratic; see [HTTP/1.1 parsing](./http1-parsing.md#measured)                                     |
| Result                | [32 fields inline][request], 32 bytes each, returned by value                                                  | A copy of over 1 KiB per request, and a limit too low for browsers                                 |
| `Connection`          | [Substring search][semantics]                                                                                  | `not-close` closes the connection                                                                  |
| `Host`                | Not checked                                                                                                    | Against [RFC 9112 §3.2][r9112-32]                                                                  |

### The server module

[`serveConnection`][serve] receives, parses, calls a delegate and writes.

| Property          | Today                                                                                              | Consequence                                                                                                                           |
| ----------------- | -------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| Bodies            | [Neither read nor skipped][serve-reset]; the buffer is reset after each response                   | A body that arrives later is parsed as a request; a pipelined request that arrived early is lost                                      |
| Head size         | [Grows without a limit][serve-grow]                                                                | One peer can exhaust memory                                                                                                           |
| Time              | No deadline anywhere                                                                               | Slowloris                                                                                                                             |
| Receive           | A new 2 KiB buffer per read, then a copy                                                           | Two copies per byte                                                                                                                   |
| Send              | [Head and body in separate sends][write], copied in 512-byte pieces                                | With Nagle's algorithm on, [a 41 ms median latency](./measurements/index.md#two-writes-without-tcp-nodelay) for responses with a body |
| `HEAD`, `CONNECT` | No special case                                                                                    | A body in the answer to `HEAD`                                                                                                        |
| Response fields   | Status, reason and content type are [written unchecked][write]; no `Date`; no way to add a field   | Injection if a value comes from outside                                                                                               |
| Attributes        | The handler is a [`@safe` delegate][handler], may throw and allocate; each connection is a closure | Not `nothrow @nogc`                                                                                                                   |
| Failures          | Every write error becomes [errno 5][write-err]                                                     | The cause is lost                                                                                                                     |
| Tests             | The one test [formats a head by hand][server-test] and compares it with a literal                  | The server's own serializer is not under test                                                                                         |

Http11Probe gives this server 65 passes, 61 warnings and 80 failures out of 206 scored cases.

### Verdict per part

| Part                                   | Keep, change or drop                                                      |
| -------------------------------------- | ------------------------------------------------------------------------- |
| The package name and its place         | Keep                                                                      |
| "Pure function over bytes" as a design | Keep, as [sans-I/O](./concepts.md#sans-io) engines with a resume position |
| `parseRequest`, `Request`, `Header`    | Replace                                                                   |
| `serve` under a caller's `Scope`       | Keep the idea: one fiber per connection, ended by the scope               |
| `Response` with borrowed slices        | Replace with a validating serializer                                      |
| `asciiEqualFold` and its helpers       | Move to `sparkles:base` if nothing equivalent is there                    |
| `plaintext-server.d`                   | Keep as a test case for the new server                                    |

---

## What the lower layers offer

### `sparkles:event-horizon`

| Need                                     | Available                                                          | State                                                                                                           |
| ---------------------------------------- | ------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------- |
| Bytes in and out without a copy          | Owned-buffer `recv` and `send`; the buffer returns with the result | Ready                                                                                                           |
| A receive that pins no buffer while idle | [`recvSelect`][io] with a provided buffer ring                     | Single shot, Linux                                                                                              |
| Cancellation and deadlines               | `Scope`, `withDeadline`, `race`                                    | Ready, with two gaps in [`race`][race]: no staggered start, and a second winner is dropped without being closed |
| Retry with backoff and jitter            | [`Schedule`][schedule]                                             | Ready                                                                                                           |
| Virtual time                             | `TestClock`, `TestSched`, `advanceAndSettle`                       | Ready                                                                                                           |
| Capabilities as parameters               | The `Ctx` row with `RingNet`, `RingClock` and test doubles         | Ready; no resolver                                                                                              |
| Blocking calls off the loop              | [`BlockingPool`][pool]                                             | A running job cannot be abandoned, which name lookups need                                                      |
| Admission and queues                     | `Admission`, `Channel`, `CrossChannel`                             | Ready                                                                                                           |
| Several loops                            | `LoopGroup`                                                        | Ready; no `SO_REUSEPORT`                                                                                        |
| Platforms                                | `io_uring`, `kqueue`, completion ports                             | HTTP's server module is `version (linux)` only                                                                  |

### `sparkles:base`

| Need                                   | Available                                                                                                                 |
| -------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| Bounded and growing buffers            | `UniqueBuffer`, `InlineBuffer`, `HeapBuffer`, `SharedBuffer`                                                              |
| A store of connections and streams     | `Pool`, `SlotTable` and generational `Handle`s, which detect a stale reference                                            |
| Locks between loops                    | [`sparkles.base.sync`][sync]: `@nogc nothrow`, ready in `.init`, and a waiting fiber parks instead of blocking its thread |
| Vector scanning                        | `text.simd_caps`, `text.simd_io`                                                                                          |
| Numbers, percent-encoding, hex, base64 | `text.readers`, `text.writers`, `text.percent`, `text.base_codecs`                                                        |
| Errors as values                       | `Expected`                                                                                                                |

One warning applies to the readers. A prefix parser such as `readInteger` accepts `5abc` as 5, which is right for a tokenizer and wrong for `Content-Length`. A length needs a reader that takes digits only and must reach the end of the value.

---

## Work needed below HTTP

Everything here is a change to `event-horizon` that other network programs need too. The reasons and code lines are in [kernel I/O](./kernel-io.md#what-event-horizon-has-and-lacks) and [name resolution](./name-resolution.md#what-is-missing-in-event-horizon).

### Before a client can work

1. **IPv6.** [`RingNet`][ringnet] creates `AF_INET` sockets only, and the completion-port backend writes IPv4 into its connect and accept paths as well. macOS expects a length byte first in an address, which the present layout lacks. An address parser that returns an error is needed beside [`ipv4()`][ipv4], which asserts.
2. **`SOCK_CLOEXEC`** on every socket, accepted ones included.
3. **Socket options**, with `TCP_NODELAY` on by default.
4. **A gathering send**, so that head and body leave in one packet.
5. **Half-close.**
6. **A resolver capability** with abandonable lookups.
7. **Ownership of a connected stream.** [`Stream`][stream] is a copyable descriptor without a destructor. A race between addresses leaks the loser.
8. **The `kqueue` backend, before anything runs on macOS.** Three defects, each [reproduced](./platforms.md#macos-four-defects-in-one-file): a `send` to a closed peer raises `SIGPIPE` and ends the process, every socket error is reported as "try again", and an accepted socket stays blocking, so one large send stops the whole loop.
9. **`listen` may report the wrong error**: it reads `errno` [after closing the socket][errno]. A `close` that succeeds left the value alone on all three systems, so this is a risk and not an observed failure.
10. **UDP on macOS and Windows**, for HTTP/3. The verbs exist on Linux only, and there [a datagram costs thirty times more](./udp-io.md#measured) than one inside a batch. A datagram longer than the buffer is cut without a word.
11. **Registering several buffers with `io_uring`.** The binding always tells the kernel that there is one. The multishot flag for zero-copy receive is missing too ([zero copy](./zero-copy.md#zero-copy-receive)).

### Before a client can be tested

[`isByteStream`][bytestream] requires only `close()`. The live stream takes an owned buffer through a free function, and `SimNet.Stream` has a member that borrows a slice. Code written for one does not compile for the other.

| A test needs                               | [`SimNet`][simnet] today                            |
| ------------------------------------------ | --------------------------------------------------- |
| The same calls as the live network         | Different signatures                                |
| A short write, or a peer that never reads  | Every write succeeds in full; the pipe is unbounded |
| Latency, and an address that never answers | Connects or refuses at once                         |
| A reset that differs from an orderly end   | `partition` reports a reset to both sides           |
| A half-close                               | `close` ends one direction; the handle is gone      |
| Cancellation of a parked operation         | The wait loops do not check for an interrupt        |
| Chosen split points for reads              | Reads return whatever fits                          |

Half of the threats in [security](./security.md#threat-model) need one of these rows. So the test network comes before the protocol, not after it.

---

## Programs that would use the client

| Program                                              | Requests                                    | Uses                                 | Shape                                                |
| ---------------------------------------------------- | ------------------------------------------- | ------------------------------------ | ---------------------------------------------------- |
| [`ci` plan][use-plan]                                | `HEAD` for `narinfo` files on binary caches | `std.net.curl` on 16 threads         | Many tiny exchanges, few hosts: a case for HTTP/2    |
| [`ci` statistics][use-stats], [`repo-stats`][use-rs] | GitHub REST and GraphQL                     | `std.net.curl`                       | JSON, token in `Authorization`, paging               |
| [`ci` cache collection][use-r2]                      | S3-compatible list and delete               | libcurl's own SigV4 signing          | Request signing needs exact control of the head      |
| [`hue`][use-hue]                                     | Reads and submits reviews on a forge        | `std.net.curl`, opt-in at build time | One interactive user; the static build links OpenSSL |
| `text-conformance`                                   | Unicode data files                          | `std.net.curl`                       | Large downloads, redirects                           |

The `ci` pipeline's design already expects this library ([decision CPD16][cpd16]). Its measurement is the first benchmark to beat: 298 outputs took 0.35 s with sixteen connections.

What they have in common decides the first version: HTTPS, response bodies from bytes to megabytes, a proxy setting on some machines, no cookies, no cache, and a caller that has **no scheduler running**. A blocking entry point that starts a loop for the call is therefore part of the client and not an extra.

---

## Not verified

- The macOS backend was run on one machine and the Windows backend under Wine only; [platforms](./platforms.md#what-counts-as-evidence) says which claim rests on what.
- The list of libcurl users comes from a text search for `std.net.curl` in `apps/` and `libs/`.

## Sources

The source files linked below, at the revision named at the top.

<!-- References -->

[base]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/base/src/sparkles/base
[bytestream]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L71-L75
[cpd16]: ../../specs/ci/pipeline/decisions.md
[eh]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon
[errno]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L342-L348
[handler]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L47-L48
[head-end]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L149-L158
[header-line]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L188-L197
[http]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http
[io]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/io.d
[ipv4]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L30-L67
[methods]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L222-L237
[parse]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L83-L145
[pool]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/blocking_pool.d#L137-L196
[r9112-32]: https://www.rfc-editor.org/rfc/rfc9112#section-3.2
[race]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/schedule.d#L412-L460
[request]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L40-L56
[ringnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L311-L384
[schedule]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/schedule.d
[semantics]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L199-L220
[serve-grow]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L82-L105
[serve-reset]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L118-L124
[serve]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L73-L125
[server-test]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L170-L197
[simnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L87-L318
[stream]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/io.d#L45-L79
[sync]: ../../specs/base/sync/SPEC.md
[tree]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241
[use-hue]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/apps/hue/src/forge_client.d#L9-L26
[use-plan]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/apps/ci/src/pipeline_plan.d#L948
[use-r2]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/apps/ci/src/r2_gc.d#L507
[use-rs]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/apps/repo-stats/src/repo_stats/transport.d#L13
[use-stats]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/apps/ci/src/ci_stats.d#L23
[write-err]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L144-L150
[write]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L127-L168
