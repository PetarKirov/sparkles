# curl / libcurl (C)

A C client library with a public vulnerability record long enough to read as a specification: 258 advisories, of which 31 are one bug, "this pooled connection was not the one the request needed".

| Field                | Value                                                                                                                                             |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language             | C                                                                                                                                                 |
| License              | [curl license][c-license] (MIT/X derivative)                                                                                                      |
| Repository           | [curl/curl][repo]                                                                                                                                 |
| Reviewed revision    | `eae1026b77ead7f33425e03b678f4afe42a10294` (`8.25.0-DEV`, December 30, 2026); latest release [`8.24.0`][rel824] (December 9, 2026)                |
| Category             | Client library (`libcurl`) and command-line tool                                                                                                  |
| HTTP/1.1             | Own line-based parser                                                                                                                             |
| HTTP/2               | [nghttp2](./nghttp2.md) inside a connection filter                                                                                                |
| TLS                  | Pluggable backends (OpenSSL family, GnuTLS, wolfSSL, mbedTLS, Schannel, Rustls)                                                                   |
| I/O model            | Non-blocking, readiness-driven state machine (`multi`); the blocking `easy` call is a loop over it                                                |
| Related in this tree | [nghttp2](./nghttp2.md), [client policy](./client-policy.md), [name resolution](./name-resolution.md), [TLS](./tls.md), [security](./security.md) |

---

## Overview

### What it solves

`libcurl` performs a transfer described by a bag of options, over whichever protocol, proxy, TLS library and address family turn out to be needed. The application sees one handle. Behind it are a connection pool, a resolver, address and protocol races, up to two proxies in a row, and a retry path for connections that died in the pool.

Two parts matter most to `sparkles:http`. The first is the **connection filter** architecture, which is the clearest published answer to "how do TCP, SOCKS, CONNECT, TLS, HTTP/2 and the races between them compose?". The second is the **pool match function**, because its history lists nearly every property that a connection can have and a request can care about.

### Design philosophy

The internals document for connection filters states the central idea ([doc][c-filters-doc]):

> _"The most important feat of connection filters is that they can be stacked on top of each other (or "chained" if you prefer that metaphor)."_

A connection is a stack, for example `conn -> cf-ssl -> cf-socket` for a direct HTTPS request, or `conn -> cf-ssl -> cf-http-proxy -> cf-ssl -> cf-socket` for one through an HTTPS proxy. Each layer has the same interface, so a tunnel inside a tunnel needs no special case.

Three further habits show throughout the code:

- **Compatibility beats strictness on input, except where security has been demonstrated.** Obsolete line folding, bare `LF` and repeated equal `Content-Length` values are accepted; `CR` inside a header and `NUL` are not.
- **Every external quantity eventually gets a constant.** Most of the limits below were added after an advisory.
- **Names for the endpoints of a request.** After repeated confusion between "the host in the URL", "the host we connected to" and "the proxy", the code now has distinct objects and [documents them][c-peers].

---

## How it works

An `easy` handle is one transfer and its options. A `multi` handle owns many transfers, the pool, the DNS cache and the TLS session cache, and advances every transfer through a state machine (`CONNECT`, `CONNECTING`, `PROTOCONNECT`, `DO`, `PERFORMING`, `DONE` and others) whenever its sockets or timers are ready. `curl_easy_perform` builds a private `multi` and loops.

| Object              | Lives in                 | Role                                                                                   |
| ------------------- | ------------------------ | -------------------------------------------------------------------------------------- |
| `Curl_easy`         | `urldata.h`              | Transfer: options, credentials, current and initial origin, progress                   |
| `Curl_multi`        | `multi.c`                | Driver: transfers, pool, caches, timers                                                |
| `connectdata`       | `urldata.h`              | Connection: origin, proxies, credentials, filter chain                                 |
| `Curl_cfilter`      | [`cfilters.h`][c-cf-h]   | One layer of a connection                                                              |
| `cpool`             | [`conncache.c`][c-cpool] | Connection pool                                                                        |
| `Curl_peer`         | `peer.c`                 | An endpoint: scheme, host, port, IPv6 zone                                             |
| `Curl_creds`        | `vauth/`                 | Reference-counted credentials with their source ([doc][c-creds])                       |
| client writer chain | `sendf.c`, `cw-*.c`      | Response side: transfer decoding, content decoding, pause buffer, application callback |

The filter chain is assembled lazily by one more filter, `cf-setup`, which advances through a fixed order ([enum][c-setup]): happy eyeballs, SOCKS, HTTP proxy, HAProxy header, TLS, protocol. That sequence is the whole truth about layering in one place.

---

## 1. Architecture & I/O boundary

A filter implements about a dozen functions ([typedefs][c-cf-h]): `connect`, `shutdown`, `adjust_pollset`, `data_pending`, `send` (with an end-of-stream flag), `recv`, `conn_is_alive`, `conn_keep_alive`, `cntrl` for broadcast events, and `query` for asking the stack a question. Several details are the result of experience:

- **`send` carries `eos`.** The filter that frames HTTP/2 must know that no more body is coming in order to set `END_STREAM` on the last `DATA` frame instead of sending an empty one.
- **`conn_is_alive` also reports whether input is pending**, because "readable while idle" means different things for HTTP/1.1 and HTTP/2.
- **`query` replaces downcasts.** Asking for the socket, the ALPN result, the stream limit or the connect timestamps goes down the stack until a filter answers.
- **`cntrl` broadcasts lifecycle events** such as "transfer attached", "paused" and "done" to all layers, which is how an HTTP/2 filter learns that one stream should stop crediting its window.
- **Filter types are flags.** To learn whether a connection is encrypted, the code walks down from the top; finding an `IP_CONNECT` filter before an `SSL` filter means it is not ([doc][c-filters-types]).

The protocol code is _not_ [sans-I/O](./concepts.md#sans-io). Filters pull from the layer beneath them, return `CURLE_AGAIN`, and report interest through `adjust_pollset`. The HTTP/1 tunnel, the HTTP/2 filter and the TLS filters can still be tested over other filters, and curl does so with debug filters that shorten or block writes, but there is no pure core to drive from a byte string.

Threading is by handle: a `multi` and everything in it belong to one thread at a time. A `share` object can lend the pool, DNS cache and other state to several threads under application-supplied locks.

## 2. HTTP/1.1 parsing & framing

Responses are read into a dynamic buffer line by line. [Message framing](./concepts.md#message-framing) is decided as follows:

| Situation                                                     | Behaviour                                                                       | Source             |
| ------------------------------------------------------------- | ------------------------------------------------------------------------------- | ------------------ |
| Several `Content-Length` values, or a comma-separated list    | Accepted if all are equal; otherwise `CURLE_WEIRD_SERVER_REPLY`                 | [code][c-cl]       |
| `Content-Length` too large for a 64-bit integer               | Ignored; body runs to connection close (an error if a maximum file size is set) | [code][c-cl]       |
| `Transfer-Encoding` on `HEAD` or 304                          | Ignored, citing RFC 9112 §6.1                                                   | [code][c-te]       |
| `Transfer-Encoding` without `chunked`                         | Body runs to close; `Content-Length` ignored; connection not reused             | [code][c-te]       |
| Both `Transfer-Encoding: chunked` and `Content-Length`        | Chunked wins                                                                    | [code][c-size]     |
| A coding listed after `chunked`                               | Rejected                                                                        | [code][c-ce-build] |
| `chunked` twice                                               | Second one ignored                                                              | [code][c-ce-build] |
| A transfer coding other than `chunked` that was not requested | Rejected                                                                        | [code][c-ce-build] |
| `CR` not followed by `LF`, or `NUL`, in a header line         | Rejected                                                                        | [code][c-verify]   |
| Line without a colon                                          | Rejected                                                                        | [code][c-verify]   |
| Obsolete line folding                                         | Accepted                                                                        | [code][c-verify]   |

Trailers are collected into a buffer capped at 4 KiB and validated like headers.

Bytes that remain after a complete response on a connection that is not multiplexed are not treated as the next response. This, with the idle check described below, is the client side of [response smuggling](./concepts.md#request-smuggling).

## 3. HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

`cf-h2` wraps an nghttp2 session and presents it as a filter, so HTTP/2 also works towards a proxy (`cf-h2-proxy`). What curl adds to the library is a [flow control](./concepts.md#flow-control) policy ([constants][c-h2-const]):

| Constant                        | Value                         | Purpose                                                           |
| ------------------------------- | ----------------------------- | ----------------------------------------------------------------- |
| `H2_CHUNK_SIZE`                 | 16 KiB                        | Unit for all HTTP/2 buffers                                       |
| `H2_STREAM_WINDOW_SIZE_INITIAL` | 64 KiB                        | Announced in `SETTINGS`                                           |
| `H2_STREAM_WINDOW_SIZE_MAX`     | 10 MiB                        | Raised to this per stream once data is wanted                     |
| `HTTP2_HUGE_WINDOW_SIZE`        | 100 × the maximum (1,000 MiB) | Connection window                                                 |
| `H2_STREAM_SEND_CHUNKS`         | 64 KiB in total               | Upload buffer, kept small so that progress reporting stays honest |

The size of the connection window is a scar. The comment explains that paused streams hold their received quota in the connection window, and that if it runs out "the server is blocked from sending us any data" ([comment][c-h2-huge]). Making the connection window a hundred times larger than a stream window hides the problem instead of removing it: with more than a hundred paused streams it would return, and in the meantime the peer is entitled to send a great deal.

[Backpressure](./concepts.md#backpressure) is by window: automatic updates are off ([options][c-h2-opts]), and when a transfer is paused or rate limited the filter sets the stream's desired window to zero, or to the bytes the rate limit still permits ([code][c-h2-win]). Data that arrives anyway goes to a pause buffer.

Stream errors map to retry decisions:

- `REFUSED_STREAM` marks the transfer as refused and closes the connection to new work ([code][c-h2-refused]).
- `GOAWAY` stops reuse; nghttp2 reports streams above the last identifier as refused.
- `HTTP_1_1_REQUIRED` restarts the transfer with HTTP/1.1 only ([code][c-multi-retry]).

That last pair of paths produced a high-severity bug in 2026: a server that reset an upload with either code triggered a use-after-free of the transfer object ([CVE-2026-92392][cve-92392]). The state "response finished while the request is still being sent" is where HTTP/2 clients break.

## 4. TLS & ALPN

TLS is a filter, so a request through an HTTPS proxy to an HTTPS origin has two of them, with separate configurations. A single handshake offers `h2` and `http/1.1` through [ALPN](./concepts.md#alpn); only HTTP/3 needs a race.

That race is `cf-https-connect`: at most two contenders ([code][c-hc]). The second starts at once if the first has failed; after a **soft** timeout of 100 ms if the first has received no bytes at all; and after a **hard** timeout of 200 ms in any case ([timeouts][c-hc-to]). The preferred order comes from an HTTPS DNS record if there is one, then from the application's preference. The soft/hard split is a neat idea that transfers to address racing: silence is stronger evidence of a dead path than slowness.

The **session cache** key repeats the lesson of the pool. It contains scheme, host, port, transport, verification flags, TLS version range, options, cipher lists, CA and CRL paths, pinned key, automatic client certificate choice, client certificate identity and the backend ([code][c-scache]). Scheme was added in 2026 after [CVE-2026-111950][cve-111950]. Resuming a session skips certificate verification, so anything that affects verification has to be in the key.

## 5. Connection lifecycle (pool, DNS/Happy Eyeballs, timeouts, retries, graceful shutdown)

### The pool

All connections sit in one table indexed by a small integer. A hash from `host:port` (of the first hop, so the proxy when there is one) leads to a **bundle**, a sparse bitset of table indices ([struct][c-bundle]). Another bitset marks the idle ones. A lookup tries the transfer's last connection first, then walks the bundle and calls the match function for each ([code][c-find]). The key is therefore two-stage: a cheap hash that narrows, and a full predicate that decides.

Choices worth noting:

- **Attachment happens under the pool lock**, at the moment of the match, "so the connection does no longer appear idle and can be reaped" ([code][c-attach]).
- **Limits count connections that are still shutting down.** Per-host and total limits first evict idle connections, then cut short pending shutdowns ([code][c-limits]).
- **The default size adapts**: twice the number of attached transfers, evicting only connections idle for at least a second ([code][c-idle]).
- **Idle connections expire** after 118 seconds; any connection expires after 24 hours ([defaults][c-ages]). The security document asks applications with strict certificate requirements to lower the second.
- **An idle non-multiplexed connection with input pending is dead**, following [RFC 9112 §9.2][rfc9112-92]. The input is either an unsolicited response or a TLS close notification ([code][c-healthy]).

### The match function

[`url_match_conn`][c-match] applies these checks in order. Every row has at least one advisory behind it.

| Check                            | What must agree                                                                                                                                           | Learnt from                                                                                                                                           |
| -------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| [Connect options][c-m-conn]      | not connect-only; IP version; local port and port range; interface and its `if!`/`host!` prefixes                                                         | [2020-8231][cve-2020-8231], [2026-107929][cve-107929]                                                                                                 |
| [Destination][c-m-dest]          | scheme family, host, port, IPv6 zone, `connect-to` peer                                                                                                   | [2022-27775][cve-27775] (zone)                                                                                                                        |
| [TLS use][c-m-ssluse]            | a request that requires TLS never gets a clear-text connection                                                                                            | [2026-4873][cve-4873]                                                                                                                                 |
| [Proxy][c-m-proxy]               | type, peer and **credentials** of each proxy; whether SOCKS5 authenticated; TLS configuration of the proxy                                                | [2016-0755][cve-2016-0755], [2026-3784][cve-3784]                                                                                                     |
| [TLS configuration][c-ssl-match] | about thirty fields: versions, verification flags, CA sources, CRL, client certificate and key, ciphers, curves, pinning, ECH                             | [2016-5420][cve-2016-5420], [2021-22924][cve-22924], [2022-27782][cve-27782], [2026-8932][cve-8932], [2026-80231][cve-80231], [2026-86415][cve-86415] |
| [HTTP version][c-m-ver]          | the connection's version is one the request allows                                                                                                        | (functional)                                                                                                                                          |
| [Credentials][c-m-auth]          | user, password, bearer token, delegation level                                                                                                            | [2016-8616][cve-2016-8616] (compared without case), [2022-22576][cve-22576], [2023-27536][cve-27536]                                                  |
| [Negotiate state][c-m-nego]      | an authenticated connection serves only the same credentials _and the same origin_; an unauthenticated one is not given to a request that wants Negotiate | [2015-3148][cve-2015-3148], [2026-1965][cve-1965], [2026-5545][cve-5545], [2026-8458][cve-8458], [2026-19931][cve-19931], [2026-87861][cve-87861]     |
| Multiplex limits, age, liveness  | room for another stream; younger than the maximum age; passes the health check                                                                            | (functional)                                                                                                                                          |

Counted from the project's [machine-readable advisory list][vuln-json] (258 entries as fetched on December 30, 2026; classification by this page), **31 advisories** are cases of a reuse check that lacked a property. They run from 2014 to 2026, and **14 of the 31 were published in 2026**, after a decade of fixing the same function. Eight more concern the TLS session cache.

The pattern in the omissions is consistent:

1. **A new option is added and nobody extends the comparison.** Interface prefixes, native CA store, automatic client certificate, issuer certificate.
2. **Authentication attached to the connection, not the request.** NTLM, Negotiate and GSS delegation account for ten of the 31.
3. **The comparison itself is wrong.** Case-insensitive paths, case-insensitive passwords.
4. **Identity by address.** A connection remembered by pointer, and a different one allocated at the same place ([2020-8231][cve-2020-8231]). The table index plus a monotonically increasing connection number replaced it.

### Name resolution and address racing

[Happy eyeballs][c-he] starts with IPv6, alternates families, and starts another attempt when none is running or when 200 ms have passed. At most six attempts run at once; beyond that the oldest is dropped. Two details are easy to get wrong. A completed connection is accepted _before_ the deadline is examined, "even if the application was late in calling us" ([comment][c-he-late]). And a connection that is accepted and then closed without a reply counts as _inconclusive_: it is retried after a delay instead of ending the race. See [name resolution](./name-resolution.md).

DNS answers are cached for 60 seconds regardless of their TTL ([default][c-dns]).

### Retries

[`Curl_should_retry_request`][c-retry] permits a retry in two cases, at most five times ([limit][c-retry-max]):

1. The connection was **reused** and not one byte of response arrived.
2. The stream was refused and not one byte of response arrived.

Neither case looks at the method. **curl repeats a `POST` on a fresh connection when a pooled one turns out to be dead**, provided the body can be rewound. [RFC 9110 §9.2.2][rfc9110-922] describes this as "a riskier approach"; Go and .NET do not take it for requests that have started. See [client policy](./client-policy.md#retries-and-replay).

### Shutdown

Closing is a state, not an event. A finished connection moves to a shutdown list where TLS close notifications are exchanged without blocking, and that list is bounded. An aborted transfer skips the graceful part.

## 6. Memory, buffers & backpressure

- **`bufq`** is a queue of fixed-size chunks with a maximum count, an optional shared pool of spares, and a choice between a hard and a soft limit ([doc][c-bufq]). `slurp` lets a reader fill a chunk in place; `pass` lets a writer drain one. The HTTP/2 filters are built on it, and several TLS backends use it.
- **`dynbuf`** is a growing buffer whose constructor _requires_ a maximum size. The maxima are one table in a header ([list][c-dynbuf]), which makes the memory limits of the library reviewable at a glance.
- **The pause buffer** holds what arrives after the application pauses. For decoded content it writes 4 KiB at a time, so that a small compressed input cannot expand far past the soft limit ([constants][c-pause]).
- **Response processing is a chain of writers** ordered by phase: raw, transfer decoding, protocol, content decoding, client. The order is enforced by phase number, not by the order of insertion.

HTTP/1.1 backpressure is not reading the socket. HTTP/2 backpressure is the window arithmetic of section 3.

## 7. Limits & hardening

| Limit                                      | Value                       | Source                                      |
| ------------------------------------------ | --------------------------- | ------------------------------------------- |
| One response header line                   | 100 KiB                     | [curl.h][c-maxhdr]                          |
| All response headers, in bytes             | 300 KiB                     | [http.h][c-maxresp]                         |
| Number of response headers                 | 5,000                       | [http.h][c-maxresp]                         |
| Trailer block (HTTP/1.1)                   | 4 KiB                       | [dynbuf.h][c-dynbuf]                        |
| Headers of a `CONNECT` response            | 16 KiB                      | [dynbuf.h][c-dynbuf]                        |
| Request head                               | 1 MiB                       | [dynbuf.h][c-dynbuf]                        |
| Pause buffer                               | 64 MiB                      | [dynbuf.h][c-dynbuf]                        |
| Stacked content or transfer codings        | 5                           | [content_encoding.c][c-ce-max]              |
| Decompressed size, ratio, zstd window      | left to the application     | [content_encoding.c][c-zstd]                |
| Cookie line; name plus value               | 5,000 / 4,096 bytes         | [cookie.h][c-cookie-lim]                    |
| `Set-Cookie` accepted per response         | 50                          | [cookie.h][c-cookie-lim]                    |
| Cookies sent; bytes of the `Cookie` header | 150 / 8,190                 | [cookie.h][c-cookie-lim]                    |
| HSTS entries; Alt-Svc entries              | 10,000 / 5,000              | [hsts.h][c-hsts-max], [altsvc.h][c-alt-max] |
| URL length                                 | 65,535                      | [url.h][c-maxurl]                           |
| Redirects                                  | 30                          | [url.c][c-redirs]                           |
| Connect timeout                            | 300 s                       | [connect.h][c-ctimeout]                     |
| Total timeout                              | none                        | (default of the option)                     |
| `Expect: 100-continue`                     | bodies over 1 MiB, wait 1 s | [http.h][c-expect]                          |

### What the advisories say

The 258 advisories, classified for this page with one primary category each. The list of identifiers per category is in [the notes below](#advisory-classification).

| Category                                              | Advisories | Of which 2026 | High severity | Typical root cause                                                |
| ----------------------------------------------------- | ---------: | ------------: | ------------: | ----------------------------------------------------------------- |
| Pool reuse check lacks a property                     |         31 |            14 |             2 | option added, comparison not extended                             |
| Credentials or tokens sent to the wrong party         |         25 |            16 |             2 | "same host" without port or scheme; state left on a reused handle |
| Cookies                                               |         19 |             7 |             4 | domain matching, public suffixes, trailing dots                   |
| HSTS                                                  |         10 |             2 |             0 | host not normalised before lookup (IDN, trailing dot)             |
| TLS session cache                                     |          8 |             3 |             3 | verification-relevant setting not in the key                      |
| Unbounded headers or decoding                         |          5 |             0 |             0 | limit missing, or applied per header instead of per response      |
| HTTP/2 filter                                         |          4 |             3 |             1 | stream closed while the transfer still uses it                    |
| All others (other protocols, TLS backends, tool, URL) |        156 |               |               |                                                                   |

Of the 258, two are rated critical, 41 high, 99 medium and 116 low. 88 of them were published in 2026, more than in any earlier year; the finder credits include automated scanners, so the rise measures scrutiny as well as defects.

The first two rows and the TLS session cache together are 64 advisories, a quarter of the whole record, and they share one theme: **identity**. Whose connection, whose session, whose credentials. `@safe` prevents none of them. A better key type can: see the lessons.

Redirect handling was corrected in the same way. From 4.9 to 7.82.0 the "same host" check ignored port and scheme; the advisory calls it "flawed all since it was introduced" ([CVE-2022-27774][cve-27774]). The current rule compares scheme, host and port against the origin of the **first** request ([code][c-allowed]) and drops custom `Authorization` and `Cookie` headers as well ([code][c-strip]). The first origin, not the previous hop, is the right anchor: a chain that leaves and returns must not regain or lose credentials by accident.

## 8. Performance techniques

- **Integer handles and bitsets** for transfers and connections, instead of linked lists and pointers. Iterating idle connections touches one bitset.
- **Shared chunk pools** under all streams of an HTTP/2 connection, with spares for a full window.
- **Sticky reuse** of a transfer's last connection, which keeps TCP and TLS state warm.
- **Request head and initial body in one write**: up to 64 KiB of body joins the head in the first send ([constant][c-initpost]), which is also the amount that may have to be sent twice.
- **`TCP_NODELAY` on by default**, 16 KiB receive buffer, 64 KiB upload buffer.

Header parsing is a sequence of prefix comparisons dispatched on the first letter. It is adequate for a client that reads one response at a time, and it is not a model for a fast parser; see [HTTP/1 parsing](./http1-parsing.md).

### Testing

- `runtests.pl` runs about 2,300 file-described cases against servers that the project wrote itself (`tests/server`), so malformed replies can be produced byte by byte.
- **Torture mode** repeats a test and "makes each different memory allocation fail on each successive run" ([doc][c-torture]), checking for leaks and crashes on every error path.
- A Python suite of 31 modules drives real servers (Apache httpd, nghttpx, h2o, Caddy) for `GOAWAY`, reuse, eyeballing and proxy cases ([directory][c-pytest]).

---

## 9. Lessons for `sparkles:http`

1. **Make the pool key a type, not a predicate.** Derive the key from one struct that also configures the connection, compare it member by member by introspection, and fail compilation if a member is not classified as _part of the key_ or _explicitly irrelevant_. This is the one mechanism that would have stopped the most frequent cause: a new option without a new comparison. The same struct should key the TLS session cache.
2. **Do not support connection-bound authentication in the shared pool.** NTLM and Negotiate over HTTP/1.1 authenticate the connection. If they are ever added, such a connection should leave the pool and belong to one client identity.
3. **Name the endpoints.** `Origin` (scheme, host, port), `Peer` (where bytes go) and `Proxy` should be different types. Credentials should carry the `Origin` they were issued for, and serialization to a different one should not compile, or should at least fail.
4. **Compose with layers, and keep each layer sans-I/O.** curl's order (address race, SOCKS, `CONNECT`, TLS, protocol) is the right default. With fibers, `connect` can be straight-line code where curl needs a state machine per filter.
5. **Keep `eos` in the send interface and `input pending` in the liveness interface.**
6. **Use the completion model for idle detection.** Where curl polls an idle connection before reuse, a completion loop can leave a one-byte or multishot receive posted on every idle connection. Any completion, whether data, end of file or error, removes it from the pool at once. This narrows the stale-connection race but does not close it.
7. **Accept a completed connect before checking the deadline**, and count connections in shutdown against the limits.
8. **Bound the connection window to memory you are willing to hold**, and give a paused stream a small window from the start. The 1,000 MiB window is what happens when streams are over-credited and then paused.
9. **Default to not repeating a non-idempotent request** on a dead pooled connection, and make the exception an explicit property of the request.
10. **Limit decoded output.** curl limits the number of codings and leaves the output size to the application.
11. **Copy torture mode.** An allocator that fails at step _n_ and a simulated network that fails at operation _n_ are the same loop, and `SimNet` makes the second one deterministic.

---

## Strengths

- The filter chain composes proxies, TLS and protocol races without special cases, and one small file states the order.
- The match predicate is explicit, ordered and readable, and its history is public.
- Memory limits are named constants gathered in a few headers.
- Exhaustive allocation-failure testing and servers that can misbehave on demand.
- A complete, honest and machine-readable vulnerability record.

## Weaknesses

- Over 300 mutable options on a long-lived handle; several advisories are state from a previous transfer that leaked into the next.
- Pool safety rests on remembering to extend a comparison.
- No pure protocol core; HTTP/1.1 parsing is entangled with transfer state.
- Repeats non-idempotent requests on dead pooled connections.
- An HTTP/2 connection window that exceeds any reasonable memory budget.
- Lenient parsing of heads (bare `LF`, folding) that a new implementation does not need to inherit.

## Key design decisions and trade-offs

| Decision                                      | Rationale                                                  | Trade-off                                                                       |
| --------------------------------------------- | ---------------------------------------------------------- | ------------------------------------------------------------------------------- |
| Stackable filters with one interface          | Any combination of proxies, TLS and protocol versions      | Indirect calls per layer; each filter is a hand-written resumable state machine |
| Pool lookup by first hop, then full predicate | One hash for all cases; the predicate can express anything | The predicate can also omit anything                                            |
| Options on a reusable handle                  | Simple API, cheap repeated requests                        | Stale state; unclear which options affect a live connection                     |
| Retry a dead reused connection for any method | Hides the keep-alive race from applications                | A `POST` can be executed twice                                                  |
| Very large HTTP/2 connection window           | A paused stream cannot stall the others                    | No connection-level memory bound                                                |
| Lenient response parsing                      | Works with every server that a browser works with          | More states, more ambiguity between hops                                        |
| Many TLS backends                             | Runs everywhere                                            | Behaviour and checks differ per backend; many advisories are backend-specific   |
| Readiness-driven `multi`                      | Embeds in any event loop                                   | Applications that call late see timer distortion, which the code has to correct |

## Advisory classification

Identifiers are `CVE-` numbers; each has a page at `https://curl.se/docs/CVE-<year>-<number>.html`.

- **Pool reuse (31):** 2014-0015, 2014-0138, 2015-3143, 2015-3148, 2015-3236, 2016-0755, 2016-5420, 2016-7141, 2016-8616, 2020-8231, 2021-22924, 2022-22576, 2022-27775, 2022-27782, 2023-27535, 2023-27536, 2023-27538, 2026-1965, 2026-3784, 2026-4873, 2026-5545, 2026-5773, 2026-8286, 2026-8458, 2026-8932, 2026-19931, 2026-80231, 2026-86411, 2026-86415, 2026-87861, 2026-107929.
- **TLS session cache (8):** 2016-5419, 2017-7468, 2021-22890, 2021-22901, 2024-0853, 2026-111950, 2026-115529, 2026-124333.
- **Credentials to the wrong party (25):** 2003-1605, 2015-3153, 2018-1000007, 2020-8169, 2021-22876, 2022-27774, 2022-27776, 2024-11053, 2025-0167, 2025-14524, 2026-3783, 2026-6253, 2026-6429, 2026-7168, 2026-8926, 2026-8927, 2026-9079, 2026-9546, 2026-11856, 2026-86409, 2026-86413, 2026-86414, 2026-94265, 2026-94266, 2026-125701.
- **Cookies (19):** 2013-1944, 2014-3613, 2014-3620, 2015-3145, 2016-8615, 2016-8623, 2022-27779, 2022-32205, 2022-35252, 2023-38546, 2023-46218, 2025-9086, 2026-6276, 2026-8924, 2026-80255, 2026-82209, 2026-86412, 2026-92386, 2026-111481.
- **HSTS (10):** 2022-30115, 2022-42916, 2022-43551, 2023-23914, 2023-23915, 2023-27537, 2023-46219, 2024-9681, 2026-87862, 2026-87863.
- **Unbounded headers or decoding (5):** 2022-32206, 2023-23916, 2023-38039, 2024-2398, 2025-0725.
- **HTTP/2 filter (4):** 2018-1000005, 2026-10536, 2026-18924, 2026-92392.

## Sources

- [Connection filters][c-filters-doc], [peers][c-peers], [credentials][c-creds] and [`bufq`][c-bufq] internals documents
- [`lib/url.c`][c-url], [`lib/conncache.c`][c-cpool], [`lib/http.c`][c-http], [`lib/http2.c`][c-h2]
- [libcurl security considerations][c-secdoc]
- [Advisory index][sec-index] and [`vuln.json`][vuln-json]
- [RFC 9110][rfc9110], [RFC 9112][rfc9112]
- Related: [nghttp2](./nghttp2.md), [client policy](./client-policy.md), [name resolution](./name-resolution.md), [security](./security.md)

<!-- References -->

[repo]: https://github.com/curl/curl
[rel824]: https://github.com/curl/curl/releases/tag/curl-8_24_0
[sec-index]: https://curl.se/docs/security.html
[vuln-json]: https://curl.se/docs/vuln.json
[rfc9110]: https://www.rfc-editor.org/rfc/rfc9110
[rfc9110-922]: https://www.rfc-editor.org/rfc/rfc9110#section-9.2.2
[rfc9112]: https://www.rfc-editor.org/rfc/rfc9112
[rfc9112-92]: https://www.rfc-editor.org/rfc/rfc9112#section-9.2
[cve-2015-3148]: https://curl.se/docs/CVE-2015-3148.html
[cve-2016-0755]: https://curl.se/docs/CVE-2016-0755.html
[cve-2016-5420]: https://curl.se/docs/CVE-2016-5420.html
[cve-2016-8616]: https://curl.se/docs/CVE-2016-8616.html
[cve-2020-8231]: https://curl.se/docs/CVE-2020-8231.html
[cve-22924]: https://curl.se/docs/CVE-2021-22924.html
[cve-22576]: https://curl.se/docs/CVE-2022-22576.html
[cve-27774]: https://curl.se/docs/CVE-2022-27774.html
[cve-27775]: https://curl.se/docs/CVE-2022-27775.html
[cve-27782]: https://curl.se/docs/CVE-2022-27782.html
[cve-27536]: https://curl.se/docs/CVE-2023-27536.html
[cve-1965]: https://curl.se/docs/CVE-2026-1965.html
[cve-3784]: https://curl.se/docs/CVE-2026-3784.html
[cve-4873]: https://curl.se/docs/CVE-2026-4873.html
[cve-5545]: https://curl.se/docs/CVE-2026-5545.html
[cve-8458]: https://curl.se/docs/CVE-2026-8458.html
[cve-8932]: https://curl.se/docs/CVE-2026-8932.html
[cve-19931]: https://curl.se/docs/CVE-2026-19931.html
[cve-80231]: https://curl.se/docs/CVE-2026-80231.html
[cve-86415]: https://curl.se/docs/CVE-2026-86415.html
[cve-87861]: https://curl.se/docs/CVE-2026-87861.html
[cve-92392]: https://curl.se/docs/CVE-2026-92392.html
[cve-107929]: https://curl.se/docs/CVE-2026-107929.html
[cve-111950]: https://curl.se/docs/CVE-2026-111950.html
[c-license]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/COPYING
[c-filters-doc]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/internals/CONNECTION-FILTERS.md#L18-L64
[c-filters-types]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/internals/CONNECTION-FILTERS.md#L183-L200
[c-peers]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/internals/PEERS.md
[c-creds]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/internals/CREDENTIALS.md
[c-bufq]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/internals/BUFQ.md
[c-secdoc]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/libcurl-security.md
[c-cf-h]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cfilters.h#L36-L195
[c-setup]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-setup.c#L40-L49
[c-cpool]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/conncache.c
[c-url]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c
[c-http]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c
[c-h2]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c
[c-cl]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L3109-L3157
[c-te]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L3479-L3513
[c-size]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L3691-L3710
[c-verify]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L3712-L3745
[c-ce-build]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/content_encoding.c#L840-L947
[c-ce-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/content_encoding.c#L56-L62
[c-zstd]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/content_encoding.c#L603-L672
[c-h2-const]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c#L58-L86
[c-h2-huge]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c#L82-L86
[c-h2-opts]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c#L491-L498
[c-h2-win]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c#L313-L381
[c-h2-refused]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http2.c#L1757-L1764
[c-multi-retry]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/multi.c#L2078-L2108
[c-hc]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-https-connect.c#L215-L253
[c-hc-to]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-https-connect.c#L769-L770
[c-scache]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vtls/vtls_scache.c#L238-L360
[c-bundle]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/conncache.c#L63-L67
[c-find]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/conncache.c#L773-L833
[c-attach]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L1061-L1069
[c-limits]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/conncache.c#L474-L565
[c-idle]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/conncache.c#L703-L748
[c-ages]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L445-L446
[c-healthy]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/conncache.c#L1035-L1082
[c-match]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L987-L1059
[c-m-conn]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L630-L672
[c-m-dest]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L912-L930
[c-m-ssluse]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L746-L769
[c-m-proxy]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L772-L808
[c-ssl-match]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vtls/vtls_config.c#L141-L180
[c-m-ver]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L835-L866
[c-m-auth]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L893-L910
[c-m-nego]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L947-L982
[c-he]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-ip-happy.c#L735-L745
[c-he-late]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-ip-happy.c#L440-L448
[c-dns]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L377
[c-retry]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/transfer.c#L582-L620
[c-retry-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/transfer.c#L634-L640
[c-dynbuf]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/curlx/dynbuf.h#L62-L83
[c-pause]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cw-pause.c#L34-L37
[c-maxhdr]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/include/curl/curl.h#L266-L275
[c-maxresp]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.h#L153-L161
[c-initpost]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.h#L129-L142
[c-expect]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.h#L144-L151
[c-cookie-lim]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cookie.h#L97-L121
[c-hsts-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/hsts.h#L36
[c-alt-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/altsvc.h#L34
[c-maxurl]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.h#L29
[c-redirs]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L364
[c-ctimeout]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/connect.h#L45
[c-allowed]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vauth/vauth.c#L136-L150
[c-strip]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L1755-L1760
[c-torture]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/tests/TEST-SUITE.md#L166-L171
[c-pytest]: https://github.com/curl/curl/tree/eae1026b77ead7f33425e03b678f4afe42a10294/tests/http
