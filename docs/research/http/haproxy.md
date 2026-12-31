# HAProxy (C)

A TCP and HTTP proxy whose HTTP side is built from protocol-specific multiplexers that all speak one version-neutral message format, and whose connection pool states openly which requests may be put at risk by reuse.

| Field               | Value                                                                                                    |
| ------------------- | -------------------------------------------------------------------------------------------------------- |
| Language            | C                                                                                                        |
| License             | GPL-2.0 with an OpenSSL exception; exported headers LGPL ([`LICENSE`][license])                          |
| Repository          | [haproxy/haproxy][repo]                                                                                  |
| Documentation       | [`doc/configuration.txt`][configuration-txt] · [HTX API][htx-api-txt]                                    |
| Category            | Reverse proxy and load balancer; HTTP/1, HTTP/2 and HTTP/3 on both sides                                 |
| Version studied     | `3.6-dev2` ([`VERSION`][version], [changelog][changelog-l4] of December 23, 2026), commit `a70b65ade6dc` |
| Pattern             | One readiness loop and scheduler per thread; tasks and tasklets; no sleeping locks                       |
| Protocol core shape | The HTTP/1 header parser and the HTTP/2-to-HTX conversion are free of I/O; the multiplexers are not      |
| Polling back ends   | `epoll`, `kqueue`, event ports, `poll`, `select` ([`src/ev_*.c`][ev-epoll-c]); no `io_uring`             |

> HAProxy is a proxy, not a library. It is still the most useful C code base for a client: it is an HTTP client to its servers, and its documentation explains each reuse, retry and timeout decision.

---

## Overview

### What it solves

HAProxy accepts a request in one HTTP version and sends it in another, to a server it did not choose, over a connection that another client may have used. Every hard problem of HTTP shows up in that sentence: two parties that must agree on where a message ends ([request smuggling](./concepts.md#request-smuggling)), translation between versions ([semantics versus wire format](./concepts.md#semantics-versus-wire-format)), and reuse of a connection that may die at any moment ([replay and retry](./concepts.md#replay-and-retry)).

### Design philosophy

The documentation's position on lenient parsing is one paragraph long ([`configuration.txt#L10862-L10866`][configuration-txt-l10862-l10866]):

> _"By default, HAProxy complies with the different HTTP RFCs in terms of message parsing. This means the message parsing is quite strict and causes an error to be returned to the client for malformed messages. This is the desired behavior as such malformed messages are essentially used to build attacks exploiting server weaknesses, and bypass security filtering."_

The internal rules put latency first: no blocking calls, no sleeping locks, long work must be split and must yield, and a watchdog kills the process if a task holds a CPU too long ([`core-principles.txt#L128-L135`][core-principles-txt-l128-l135]).

---

## How it works

A connection carries a **mux** (multiplexer) for its protocol. The mux parses bytes into **HTX** messages in per-stream buffers and formats HTX messages back into bytes. Everything between two muxes (rules, filters, load balancing, retries) sees HTX only.

```text
client bytes                                                      server bytes
   |  recv                                                             ^  send
   v                                                                   |
[mux h1 | h2 | quic] --parse--> HTX in rxbuf --> stream / rules --> [mux h1 | h2]
   per connection                one per request    version-neutral     per connection
```

HTX is the interesting part. The document that specifies it gives the reason it exists ([`htx-api.txt#L18-L30`][htx-api-txt-l18-l30]):

> _"At the first age of the HTTP/2 in HAProxy, H2 messages were converted into H1. This was terribly unefficient because it required two parsing passes, a first one in H2 and a second one in H1, with a conversion in the middle."_

---

## Architecture & I/O boundary

**HTX stores a message as typed blocks inside one ordinary buffer.** Payloads grow from the start of the array; 8-byte block descriptors grow from the end toward them ([`htx-t.h#L30-L89`][htx-t-h-l30-l89], [`htx-t.h#L222-L227`][htx-t-h-l222-l227]). The block types are a start-line, header, end-of-headers, data, trailer, end-of-trailers, raw (tunnelled) data, a no-op and "unused" ([`htx-t.h#L205-L217`][htx-t-h-l205-l217]). When the space runs out, payloads wrap once, and after that the whole message is defragmented, which moves it.

Three rules in the specification are worth copying even without the layout:

- The end of a message is a **flag on its last block**, never inferred from an empty read ([`htx-api.txt#L227-L231`][htx-api-txt-l227-l231]).
- Bytes after the end are a different block type. _"This way, HTTP data and tunneled data are never mixed and remain distinguishable"_, and any other addition after the end crashes the process on purpose ([`htx-api.txt#L233-L238`][htx-api-txt-l233-l238]).
- A message in a buffer is _"a partial and stateless representation"_; each producer and consumer keeps its own state machine ([`htx-api.txt#L244-L246`][htx-api-txt-l244-l246]).

**What the change of format cost.** With the old design an HTTP/2 request became HTTP/1 text and passed the HTTP/1 parser, which had the last word on syntax. HTX removed that second pass and with it an accidental safety net. The fix for a `:method` injection says that earlier the pseudo-headers built a request that _"was then scrutinized by the HTTP/1 parser, leaving no room to inject invalid characters"_ ([commit `89265224d314`][fix-method], [CVE-2021-39241][cve-39241]). The fix for conflicting `Host` and `:authority` notes that _"Non-HTX versions are safe"_ for the same kind of reason ([commit `b5d2b9e154d7`][fix-host], [CVE-2021-39242][cve-39242]). A version-neutral message needs its own validity rules, applied by every producer.

**Moving buffers and saved pointers do not mix.** The changelog of the studied version alone lists more than half a dozen fixes for code that kept a start-line or header pointer across an operation that moved the message ([`CHANGELOG#L6-L23`][changelog-l6-l23]). HTX hands out offsets, but C callers turn them into pointers.

**The I/O boundary is a readiness loop.** A mux calls `rcv_buf`, and subscribes for a wake-up when nothing came ([`mux_h1.c#L4437-L4440`][mux-h1-c-l4437-l4440]). Buffers are allocated just before the read and released as soon as they are empty ([`mux_h1.c#L4446-L4447`][mux-h1-c-l4446-l4447]). A completion loop cannot do that directly: the buffer must exist while the `recv` is pending. The HTTP/1 header parser, by contrast, is a function over a contiguous slice and is directly usable as a [sans-I/O](./concepts.md#sans-io) model.

**Threads share as little as possible.** Each thread owns its scheduler and its pollers ([`core-principles.txt#L107-L110`][core-principles-txt-l107-l110]). Idle server connections are the main exception on the request path, described [below](#connection-lifecycle).

---

## HTTP/1.1 parsing & framing

`h1_headers_to_hdr_list` turns a contiguous header block into a list of name and value slices ([`h1.c#L381-L389`][h1-c-l381-l389]). It returns the byte count, zero for "not enough data", `-1` for a syntax error and `-2` when the list is full.

**Resuming costs at most one extra pass.** On incomplete input it keeps only a state and an offset. The next call runs silently to the end of the block and only then parses it for real ([`h1.c#L394-L402`][h1-c-l394-l402], [`h1.c#L1209-L1217`][h1-c-l1209-l1217]). One character at a time therefore costs two passes, not a quadratic number. picohttpparser reaches the same bound with `last_len`; see [H2O](./h2o.md#http-1-1-parsing-framing).

**Fast paths** test four bytes at a time in the request target ([`h1.c#L564-L572`][h1-c-l564-l572]) and eight, then four, in header values ([`h1.c#L946-L964`][h1-c-l946-l964]), with ordinary integer arithmetic rather than SIMD.

**What the default parser accepts and rejects:**

| Input                                             | Default behaviour                                                                                                                    |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| Bare LF as a line end in the head                 | **Accepted** ([`h1.c#L664-L666`][h1-c-l664-l666], [`h1.c#L991-L993`][h1-c-l991-l993]); RFC 9112 [section 2.2][rfc9112-2.2] allows it |
| Bare LF after a chunk size                        | Rejected ([`h1.h#L483-L488`][h1-h-l483-l488])                                                                                        |
| Space or other non-token byte before the colon    | Rejected ([`h1.c#L886-L891`][h1-c-l886-l891])                                                                                        |
| Empty header name                                 | Rejected ([`h1.c#L877-L882`][h1-c-l877-l882]), after CVE-2023-25725                                                                  |
| NUL in a value                                    | Rejected ([`h1.c#L970-L983`][h1-c-l970-l983]); other control bytes only under hardening                                              |
| Obsolete line folding                             | Replaced by spaces ([`h1.c#L923-L935`][h1-c-l923-l935])                                                                              |
| `Transfer-Encoding` and `Content-Length` together | `Content-Length` removed, connection closed after the exchange ([`h1.c#L1375-L1389`][h1-c-l1375-l1389])                              |
| `Transfer-Encoding` in HTTP/1.0                   | Connection closed after the exchange ([`h1.c#L1390-L1393`][h1-c-l1390-l1393])                                                        |
| `chunked` twice, or not last in a request         | Rejected ([`h1.c#L75-L103`][h1-c-l75-l103])                                                                                          |
| Any transfer coding other than `chunked`          | `422` for a request, `502` for a response ([`mux_h1.c#L2193-L2208`][mux-h1-c-l2193-l2208])                                           |
| Several equal `Content-Length` values             | Merged into one; different, empty or overflowing values rejected ([`http.c#L788-L878`][http-c-l788-l878])                            |
| Chunk size of more than 13 hex digits             | Rejected ([`h1.h#L456-L462`][h1-h-l456-l462])                                                                                        |
| Two different `Host` values                       | Rejected ([`h1.c#L1155-L1169`][h1-c-l1155-l1169])                                                                                    |
| Absolute-form authority that contradicts `Host`   | Rejected ([`h1.c#L1332-L1344`][h1-c-l1332-l1344])                                                                                    |

The 13-digit limit is not about HAProxy's own integers. The comment says larger values must never reach software written in _"languages that use floats for their integers"_ ([`h1.h#L457-L460`][h1-h-l457-l460]).

Closing after `Transfer-Encoding` plus `Content-Length` is a MUST for a server in RFC 9112 [section 6.1][rfc9112-6.1]. HAProxy keeps a global switch to turn the close off ([`h1.c#L25-L29`][h1-c-l25-l29]).

**Leniency is an explicit, per-rule list.** `option accept-invalid-http-request` is now named `option accept-unsafe-violations-in-http-request`, and the manual enumerates each relaxed rule ([`configuration.txt#L10874-L10911`][configuration-txt-l10874-l10911]). It _"should never be enabled by default as it hides application bugs and open security breaches"_ ([`configuration.txt#L10913-L10915`][configuration-txt-l10913-l10915]). A message accepted only because of the option is still captured, so an operator can see it with `show errors` ([`configuration.txt#L10917-L10920`][configuration-txt-l10917-l10920]).

**The upload that the response makes pointless.** HTTP/1 has no way to cancel a request body. When the response is complete before the request is, HAProxy now reads and discards the rest instead of closing, because closing with unread data makes the kernel send a reset that can destroy the response in flight ([commit `077906da140a`][drain]). That state, `H1_CS_DRAINING`, later became a CPU-exhaustion bug ([CVE-2026-110354][cve-110354]).

---

## HTTP/2 (framing, HPACK, flow control, multiplexing, scheduling)

**Demux: one buffer, one frame at a time.** The connection has a single receive buffer. `HEADERS` followed by `CONTINUATION` frames are compacted in place: each fragment is moved over the previous padding and frame header until one contiguous HPACK block remains ([`mux_h2.c#L6447-L6511`][mux-h2-c-l6447-l6511]). A header block must therefore fit in one buffer, which bounds it without a separate limit ([`mux_h2.c#L6713-L6717`][mux-h2-c-l6713-l6717]). More than four fragments averaging under 1 KiB counts as abuse ([`mux_h2.c#L6724-L6735`][mux-h2-c-l6724-l6735]).

**HPACK state is committed before the message is judged.** After a successful decode the parser consumes the frame, and only then converts the list. A bad header is then a stream error, while the connection's compression state stays correct ([`mux_h2.c#L6602-L6608`][mux-h2-c-l6602-l6608], [`mux_h2.c#L6641-L6647`][mux-h2-c-l6641-l6647]).

**The decoder table** is one allocation: 8-byte descriptors grow from one end, strings from the other. Since the RFC accounts 32 bytes of overhead per entry and HAProxy uses 8, the saving absorbs most of the fragmentation ([`hpack-tbl-t.h#L32-L84`][hpack-tbl-t-h-l32-l84]). **The encoder** keeps no dynamic table at all. It looks a name up in the static table by length and writes every value as a plain literal, without Huffman coding ([`hpack-enc.c#L141-L210`][hpack-enc-c-l141-l210]). A known name is sent as "literal with incremental indexing", so the peer stores entries that HAProxy never refers to again. The encoder is very small and has no state; the price is more bytes on the wire and useless work in the peer's table.

**Conversion to HTX is where HTTP/2 smuggling is stopped.** `h2_make_htx_request` rejects upper-case and non-token names, forbidden characters in values and in `:path`, repeated or late pseudo-headers, `connection`, `keep-alive`, `proxy-connection`, `upgrade` and `transfer-encoding`, and any `te` except `trailers` ([`h2.c#L357-L413`][h2-c-l357-l413], [`h2.c#L484-L493`][h2-c-l484-l493]). `:authority` replaces every `Host` ([`h2.c#L443-L470`][h2-c-l443-l470]), and the `content-length` is compared with the `DATA` actually received ([`mux_h2.c#L6685-L6690`][mux-h2-c-l6685-l6690]).

**Receive windows come from a shared block of buffers.** The connection window is opened to its maximum at once ([`mux_h2.c#L474-L479`][mux-h2-c-l474-l479]), so only stream windows control the peer. Each stream always owns one buffer. Streams that are really receiving a body share 7/8 of the rest, and the advertised window follows the share ([`mux_h2.c#L3280-L3347`][mux-h2-c-l3280-l3347]). The result is rounded up toward clients and down toward servers, because a slow client behind a shared server connection is what causes head-of-line blocking there. The default pool is about 1600 KiB: 100 streams of 16 KiB each ([`configuration.txt#L4906-L4918`][configuration-txt-l4906-l4918]).

**Sending** uses a ring of at most 32 buffers per connection ([`mux_h2-t.h#L195`][mux-h2-t-h-l195]), and never more buffers than streams ([`mux_h2.c#L7800-L7807`][mux-h2-c-l7800-l7807]). Streams wait in three first-in, first-out lists: blocked by the connection window, waiting to send, and blocked for other reasons ([`mux_h2.c#L99-L101`][mux-h2-c-l99-l101]). The connection-window list is served first because those streams had already been chosen ([`mux_h2.c#L5099-L5105`][mux-h2-c-l5099-l5105]). A stream that was not waiting yields to those that are ([`mux_h2.c#L8548-L8561`][mux-h2-c-l8548-l8561]).

**There is no prioritisation.** Dependency and weight are skipped: _"we don't support PRIORITY"_ ([`mux_h2.c#L6530-L6531`][mux-h2-c-l6530-l6531]). Round-robin by arrival is the whole policy.

**Concurrency counts resources, not protocol state.** This is why rapid reset did little here. A cancelled stream leaves the protocol's count, but its internal half may still be attached. HAProxy refuses to read the next `HEADERS` while the number of _attached_ stream connectors exceeds the limit ([`mux_h2.c#L1252-L1257`][mux-h2-c-l1252-l1257], [`mux_h2.c#L3812-L3814`][mux-h2-c-l3812-l3814]) and resumes when one leaves ([`mux_h2.c#L6083-L6088`][mux-h2-c-l6083-l6088]). The project states the principle as _"HAProxy counts allocated resources"_, in code from version 1.9 of 2018 ([HAProxy blog, October 2023][rapid-reset]).

---

## TLS & ALPN

- **Server side:** a TLS listener without an explicit list offers `h2,http/1.1` ([`configuration.txt#L18358-L18363`][configuration-txt-l18358-l18363]). A global switch, `tune.h2.fe.enabled`, removes `h2` from every listener at once; the manual calls it an _"emergency kill-switch"_ ([`configuration.txt#L4922-L4938`][configuration-txt-l4922-l4938]).
- **Client side:** HTTP/2 to a server must be requested with `alpn` ([`configuration.txt#L19676-L19689`][configuration-txt-l19676-l19689]). `verify` defaults to `required` ([`configuration.txt#L21352-L21356`][configuration-txt-l21352-l21356]). The name sent and verified comes from `sni`, which defaults to the request's `Host` without the port ([`configuration.txt#L21163-L21170`][configuration-txt-l21163-l21170]). With neither `sni` nor `verifyhost`, _"the certificate's names are ignored"_ ([`configuration.txt#L21347-L21352`][configuration-txt-l21347-l21352]). A client library must not have that last state.
- **ALPN is remembered per connection key.** After one handshake the negotiated protocol is stored, but it is used for the next connection only if the pool key matches ([`connection.c#L470-L477`][connection-c-l470-l477]).
- **Record size:** `tune.ssl.maxrecord` limits the first writes of a transfer and applies again after 1000 ms of silence; the default, 0, means no limit ([`configuration.txt#L6163-L6176`][configuration-txt-l6163-l6176], [`configuration.txt#L5207-L5216`][configuration-txt-l5207-l5216]). The author's advice is a size that fits one or two TCP segments.
- **kTLS** is experimental and refused by default on OpenSSL versions with a stream-corrupting bug: the library keeps a reference to the caller's buffer after a blocked send ([`configuration.txt#L18932-L18937`][configuration-txt-l18932-l18937], [`ssl_sock.c#L6415-L6436`][ssl-sock-c-l6415-l6436]). That is a buffer-ownership bug of the kind an owned-buffer API is meant to exclude.

---

## Connection lifecycle

**The pool key** covers the server, the connection name, the destination and source addresses, the PROXY protocol line and the socket's mark and TOS ([`configuration.txt#L9975-L9983`][configuration-txt-l9975-l9983]). The connection name is the `sni` expression by default.

**Reuse is a statement about who can retry.** The four modes of `http-reuse` ([`configuration.txt#L9989-L10036`][configuration-txt-l9989-l10036]):

| Mode         | First request of a client session             | Later requests    |
| ------------ | --------------------------------------------- | ----------------- |
| `never`      | New connection                                | The session's own |
| `safe`       | New connection (**default**)                  | Any idle one      |
| `aggressive` | Only connections already reused at least once | Any idle one      |
| `always`     | Any idle one, preferring those reused before  | Any idle one      |

The reasoning behind `safe`: a client whose own keep-alive connection dies knows it may retry, but a client that just opened a fresh connection does not expect a silent failure. HAProxy must not put the first request in that position. If a reused connection fails without a response byte, HAProxy closes the client side without a message: _"The client is required to retry"_ ([`http_ana.c#L1821-L1833`][http-ana-c-l1821-l1833]). A second way to earn reuse is to be able to replay. With `retry-on` covering connection failure, disconnection and timeout, even a first request may use an idle connection ([`backend.c#L1735-L1742`][backend-c-l1735-l1742]).

A connection is "safe" once it has served a second request ([`mux_h1.c#L1318`][mux-h1-c-l1318], [`mux_h1.c#L1379`][mux-h1-c-l1379]); an HTTP/2 connection counts as safe immediately ([`mux_h2.c#L6034`][mux-h2-c-l6034]). In `safe` mode a multiplexed server connection is reserved for one client session while it has open streams, so one slow client cannot block another ([`configuration.txt#L10007-L10012`][configuration-txt-l10007-l10012], [`backend.c#L1435-L1441`][backend-c-l1435-l1441]). Connections with NTLM-style authentication are private and never shared ([`configuration.txt#L10038-L10043`][configuration-txt-l10038-l10043]).

**Return to the pool.** After an exchange, an HTTP/1 server connection with unread bytes in its input buffer is closed, not pooled ([`mux_h1.c#L1327-L1338`][mux-h1-c-l1327-l1338]). An idle connection stays subscribed for reads ([`mux_h1.c#L1375-L1377`][mux-h1-c-l1375-l1377]), so a server close or stray data is noticed before the next request.

**Size and expiry adapt to use.** By default the number of idle connections per server is unlimited and the purge interval is 5 s ([`server.c#L2995-L2996`][server-c-l2995-l2996]). At each interval HAProxy closes half of the excess over the recent peak of used connections ([`server.c#L8457-L8478`][server-c-l8457-l8478]), so there is no fixed idle timeout to tune. Two descriptor thresholds act on the whole process: above 20 % nothing more is pooled, above 25 % idle connections are killed when a new one must be opened ([`configuration.txt#L5568-L5581`][configuration-txt-l5568-l5581]). HTTP/2 connections can be probed with a `PING` every `idle-ping` interval, off unless configured ([`configuration.txt#L20161-L20172`][configuration-txt-l20161-l20172]).

**Sharing between threads is a takeover.** A thread that finds no idle connection tries the others in its thread group, with try-locks, and migrates the connection's descriptor, timers and tasks to itself ([`backend.c#L1364-L1405`][backend-c-l1364-l1405], [`mux_h1.c#L6275-L6319`][mux-h1-c-l6275-l6319]). It costs a lock on every use of the thread's own list as well ([`backend.c#L1318-L1323`][backend-c-l1318-l1323]).

**DNS and address selection.** A server line holds one address; the resolver updates it in the background and `resolve-prefer` picks the family, IPv6 by default ([`configuration.txt#L20944-L20953`][configuration-txt-l20944-l20953]). There is no racing of addresses ([Happy Eyeballs](./concepts.md#happy-eyeballs)). A small helper checks whether IPv6 is routable at all by connecting a UDP socket, which sends no packet, and caches the answer for 30 s ([`sock_inet.c#L489-L525`][sock-inet-c-l489-l525]).

**Timeouts are split by what they defend against:**

| Timeout                   | Kind                       | Covers                                                         | Source                                                               |
| ------------------------- | -------------------------- | -------------------------------------------------------------- | -------------------------------------------------------------------- |
| `timeout connect`         | Total                      | One connection attempt                                         | [`configuration.txt#L15768-L15785`][configuration-txt-l15768-l15785] |
| `timeout queue`           | Total                      | Waiting for a free slot on the server                          | [`configuration.txt#L15926`][configuration-txt-l15926]               |
| `timeout client-hs`       | Total                      | The TLS handshake                                              | [`configuration.txt#L15750`][configuration-txt-l15750]               |
| `timeout http-request`    | **Total**                  | The complete request head; answers `408`                       | [`configuration.txt#L15889-L15909`][configuration-txt-l15889-l15909] |
| `timeout http-keep-alive` | Total until the first byte | Waiting for the next request; closes silently                  | [`configuration.txt#L15811-L15828`][configuration-txt-l15811-l15828] |
| `timeout client`          | Inactivity                 | Client reads and writes                                        | [`configuration.txt#L15692-L15700`][configuration-txt-l15692-l15700] |
| `timeout server`          | Inactivity                 | Server reads and writes, including time to first response byte | [`configuration.txt#L15966-L15972`][configuration-txt-l15966-l15972] |
| `timeout client-fin`      | Inactivity                 | A half-closed client connection                                | [`configuration.txt#L15732-L15735`][configuration-txt-l15732-l15735] |

The key sentence: the client timeout _"cannot offer a good protection against this abuse because it is an inactivity timeout"_ ([`configuration.txt#L15892-L15896`][configuration-txt-l15892-l15896]). None of them has a built-in value; an unset timeout is infinite ([`configuration.txt#L15709-L15716`][configuration-txt-l15709-l15716]). `http-keep-alive` falls back to `http-request`, and then to `client` ([`configuration.txt#L15868-L15871`][configuration-txt-l15868-l15871]). In HTTP/2 the choice between the keep-alive and request timers depends on whether a stream has been seen and whether bytes of a new one are waiting ([`mux_h2.c#L1050-L1073`][mux-h2-c-l1050-l1073]).

**Retries.** Three by default ([`defaults.h#L289`][defaults-h-l289]), for failed connection attempts only ([`configuration.txt#L13359-L13367`][configuration-txt-l13359-l13367], [`configuration.txt#L13463`][configuration-txt-l13463]). Anything more needs the complete request in one buffer ([`configuration.txt#L13442-L13445`][configuration-txt-l13442-l13445]) and carries the warning _"Unless you know exactly how the application deals with replayed requests, you should not use this directive"_ ([`configuration.txt#L13460-L13461`][configuration-txt-l13460-l13461]). Retries to the same server wait up to one second, except when the failure was on a reused connection ([`backend.c#L2925-L2949`][backend-c-l2925-l2949]).

**Graceful shutdown.** On soft-stop an HTTP/1 response gets `Connection: close`, and an HTTP/2 connection gets a `GOAWAY` with the highest possible stream ID, so nothing in flight is refused ([`mux_h2.c#L5538-L5549`][mux-h2-c-l5538-l5549]). `close-spread-time` spreads the closes randomly so that all clients do not reconnect together ([`configuration.txt#L2398-L2411`][configuration-txt-l2398-l2411]), and `hard-stop-after` bounds the wait ([`configuration.txt#L3069-L3079`][configuration-txt-l3069-l3079]). For planned renewal and for misbehaving peers, the `GOAWAY` names a stream ID one full concurrency window ahead of the last one seen ([`mux_h2.c#L3945-L3958`][mux-h2-c-l3945-l3958]). That needs one frame where RFC 9113 [section 6.8][rfc9113-6.8] suggests two, and works because the client cannot have more streams in flight than that.

---

## Memory, buffers & backpressure

- **One buffer size.** Everything uses 16 KiB buffers from per-thread pools ([`defaults.h#L80-L82`][defaults-h-l80-l82], [`core-principles.txt#L39-L43`][core-principles-txt-l39-l43]). 1 KiB of it is kept free for added headers, so a request head may be at most 15 KiB ([`defaults.h#L76-L79`][defaults-h-l76-l79], [`defaults.h#L93-L96`][defaults-h-l93-l96]).
- **Two more classes exist for exceptions.** Small buffers of 1 KiB are used for HTTP/3 response headers, and by opt-in elsewhere. Large buffers are off by default and never used implicitly ([`configuration.txt#L4590-L4611`][configuration-txt-l4590-l4611]).
- **Admission by criticality.** When memory is short, an allocation says what it is for, and the order is chosen so that memory is released first: a transmit buffer may use all four emergency buffers of the thread, a new receive buffer none ([`dynbuf-t.h#L56-L86`][dynbuf-t-h-l56-l86], [`dynbuf.h#L125-L146`][dynbuf-h-l125-l146]). A waiter goes into a queue and is called back. The per-process cap that would use this mechanism is off by default, with a frank warning that some tasks may freeze under sustained shortage ([`configuration.txt#L4548-L4560`][configuration-txt-l4548-l4560]).
- **Backpressure is blocking the demux.** When a stream's buffer is full or no shared receive buffer is left, the connection stops parsing ([`mux_h2-t.h#L48-L49`][mux-h2-t-h-l48-l49]). It is safe because windows are computed from the same pool of buffers, so a well-behaved peer never fills it.
- **Reserve plus "wait for room" can deadlock.** Trailers that filled the receive buffer could not be moved to a channel that keeps 1 KiB in reserve, so the stream waited for space that could never appear. An assertion turned this into a process crash ([CVE-2026-145758][cve-145758], [fix][fix-trailers]). The fix: if the destination is empty and the item still does not fit, fail the stream.

---

## Limits & hardening

| Limit                                 | Default                                 | On violation                                  | Source                                                                                                           |
| ------------------------------------- | --------------------------------------- | --------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| Message head                          | 15360 B (16384 less 1024)               | `431` in the HTTP/1 mux; `502` for a response | [`defaults.h#L74-L96`][defaults-h-l74-l96], [`h1_htx.c#L188-L197`][h1-htx-c-l188-l197]                           |
| Header count                          | 101 including the start line            | `400` or `502`                                | [`defaults.h#L153-L157`][defaults-h-l153-l157], [`configuration.txt#L5169-L5174`][configuration-txt-l5169-l5174] |
| Header name / value in HTX            | 255 B / 1048575 B                       | Message rejected                              | [`htx-t.h#L229-L236`][htx-t-h-l229-l236]                                                                         |
| HTTP/2 concurrent streams             | 100 per side                            | `REFUSED_STREAM` and a glitch; demux pauses   | [`mux_h2.c#L502-L504`][mux-h2-c-l502-l504], [`mux_h2.c#L2280-L2286`][mux-h2-c-l2280-l2286]                       |
| HTTP/2 initial stream window          | 16384 B                                 | Grows by sharing                              | [`configuration.txt#L5098-L5109`][configuration-txt-l5098-l5109]                                                 |
| HTTP/2 receive buffers per connection | about 1600 KiB                          | Window shrinks                                | [`configuration.txt#L4906-L4918`][configuration-txt-l4906-l4918]                                                 |
| HTTP/2 maximum frame size             | The larger of 16384 and the buffer size | Connection error                              | [`configuration.txt#L5136-L5143`][configuration-txt-l5136-l5143]                                                 |
| HPACK table                           | 4096 B, at most 65536                   | -                                             | [`configuration.txt#L5091-L5096`][configuration-txt-l5091-l5096]                                                 |
| HTTP/2 total streams per connection   | Unlimited                               | `GOAWAY`, then `ENHANCE_YOUR_CALM`            | [`configuration.txt#L5041-L5074`][configuration-txt-l5041-l5074]                                                 |
| `RST_STREAM` frames per wake-up       | Unlimited                               | Connection moved to a low-priority queue      | [`configuration.txt#L5029-L5039`][configuration-txt-l5029-l5039]                                                 |
| Glitches per connection               | Unlimited                               | Graceful close at 75 %, kill at 100 %         | [`mux_h2.c#L495-L496`][mux-h2-c-l495-l496], [`mux_h1.c#L90-L91`][mux-h1-c-l90-l91]                               |

The manual still says `400` for an oversized request head ([`configuration.txt#L4579-L4583`][configuration-txt-l4579-l4583]); the HTTP/1 code sets 431. HAProxy does not announce its header limit in HTTP/2, _"it seems that clients don't take care of it"_ ([`mux_h2.c#L2482-L2485`][mux-h2-c-l2482-l2485]).

**Glitches** are HAProxy's general answer to protocol abuse. A glitch is _"any unexpected event that may occasionally happen but if repeated a bit too much, might indicate a misbehaving or completely bogus peer"_ ([`mux_h2.c#L1882-L1887`][mux-h2-c-l1882-l1887]). One counter per connection covers a reset before the application started, a reduced initial window, a zero window update, fragmented header blocks and some fifty other events, each with a text label for statistics. The response is graduated ([`mux_h2.c#L1893-L1920`][mux-h2-c-l1893-l1920]):

1. At 75 % of the threshold, close gracefully, so an honest but clumsy client simply reconnects.
2. At 100 %, close with `ENHANCE_YOUR_CALM`, but only if the thread's CPU usage is above `tune.glitches.kill.cpu-usage` ([`configuration.txt#L4783-L4798`][configuration-txt-l4783-l4798]).

Both thresholds default to zero, meaning off. The manual suggests hundreds or thousands ([`configuration.txt#L4952-L4962`][configuration-txt-l4952-l4962]). A new implementation can choose a non-zero default because it has no installed base to surprise.

**Hardening profiles**, new in this development series, separate "valid by the RFC" from "wanted here". A profile is a bitmap of nineteen checks ([`http-t.h#L240-L264`][http-t-h-l240-l264]) attached to a listener or a server, so requests and responses use the same code. Listeners without one choose by source address: private ranges are `trusted`, everything else `untrusted` ([`configuration.txt#L35261-L35289`][configuration-txt-l35261-l35289]). `untrusted` turns the tolerant rows of the parsing table into rejections: line folding, control characters, `Content-Length` with `Transfer-Encoding`, duplicate or zero-padded lengths ([`configuration.txt#L35317-L35336`][configuration-txt-l35317-l35336]). Bare LF is not in the list.

**CVEs that changed the design:**

| CVE                           | Cause                                                                                                           | General rule                                                         |
| ----------------------------- | --------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| [CVE-2021-40346][cve-40346]   | A header name over 255 bytes overflowed its 8-bit length into the value length and forged a header name         | Check before packing; a narrower field needs a checked constructor   |
| [CVE-2021-39240][cve-39240]   | A `:scheme` such as `http://other` was pasted into the URI                                                      | Validate each pseudo-header; keep the parts separate                 |
| [CVE-2021-39241][cve-39241]   | A space in `:method` shifted the fields of the HTTP/1 request line                                              | Validate for the _output_ grammar, not only the input one            |
| [CVE-2021-39242][cve-39242]   | `Host` and `:authority` could differ on the two sides                                                           | One authority per message, decided once                              |
| [CVE-2020-11100][cve-11100]   | An empty name and value fitted into zero bytes of a wrapped HPACK table and corrupted its indices               | Test zero-length entries; do not encode "no room" as a size test     |
| [CVE-2023-25725][cve-25725]   | The header list ended at the first empty name, and the parser accepted empty names                              | Never use an in-band value as a terminator                           |
| [CVE-2023-40225][cve-40225]   | An empty `Content-Length` was treated as absent and forwarded                                                   | Absent and empty are different states                                |
| [CVE-2023-45539][cve-45539]   | `#` accepted in the path, so suffix rules matched the fragment                                                  | Reject what the grammar excludes                                     |
| [CVE-2026-90678][cve-90678]   | A declared HTTP/3 `DATA` length became an HTTP/1 chunk size; fewer bytes followed and the connection was pooled | A body cut short must close the outgoing connection, never return it |
| [CVE-2026-110353][cve-110353] | The `PING` handler did not check for a short read, so the loop spun                                             | Central "is the frame complete" check before dispatch                |
| [CVE-2026-145759][cve-145759] | An over-strict assertion in `b_move`, reached by `CONTINUATION` compaction, killed the process                  | An assertion reachable from the network is a denial of service       |
| [CVE-2026-155440][cve-155440] | `HEADERS` on a stream already in error was treated as trailers                                                  | Error and closed are the same for incoming frames                    |

CVE-2021-40346 deserves a closer look, because the ingredients are common in performance-minded code. HTX packs a 4-bit type, a 20-bit value length and an 8-bit name length into 32 bits. The insert functions had a comment, `FIXME: check name.len (< 256B) and value.len (< 1MB)`, and no check ([commit `3b69886f7dcc`][fix-40346]). The duplicate check for `Content-Length` runs before indexing, so a `Content-Length` forged by the overflow passes it and reaches the server as a second, shorter length. The limits are now named constants with a warning beside them ([`htx-t.h#L229-L236`][htx-t-h-l229-l236]).

The **threat model** is written down ([`threat-model.txt#L66-L85`][threat-model-txt-l66-l85]) and includes quadratic parsing and hash flooding as security bugs. It also says that _"in a reverse proxy, servers are trusted, or ejected"_ ([`threat-model.txt#L90-L93`][threat-model-txt-l90-l93]). A client library cannot adopt that line: for it, the server is the untrusted side. Response parsing in HAProxy should therefore not be taken as a model of client hardening without checking each rule.

---

## Performance techniques

- **Align the receive so that a copy becomes a swap.** Before an HTTP/2 read into an empty buffer, HAProxy starts the read 9 bytes before the position where an HTX payload would begin, so that the frame header lands on the HTX structure and the payload is already where a message needs it ([`mux_h2.c#L5157-L5168`][mux-h2-c-l5157-l5168]). HTTP/1 does the same for bodies ([`mux_h1.c#L4418-L4423`][mux-h1-c-l4418-l4423]).
- **Zero-copy send by exchanging buffers.** If a stream's buffer holds exactly one data block that fits the frame size and both windows, the mux writes the 9-byte header in front of the block, inside space the HTX header occupied, and swaps the two buffers. Not a payload byte moves ([`mux_h2.c#L7816-L7894`][mux-h2-c-l7816-l7894]). The comment calls it _"the situation that happens all the time with large files"_.
- **Copy when it is small.** Up to a quarter of a buffer is copied rather than starting a new one ([`mux_h2.c#L7838-L7850`][mux-h2-c-l7838-l7850]).
- **First read is shorter** by the 1 KiB reserve, so that the head can be handed over by a pointer swap and the next read is a full one ([`mux_h1.c#L4390-L4410`][mux-h1-c-l4390-l4410]).
- **Kernel splicing** for HTTP/1 bodies needs an empty input buffer, an empty output buffer and a pipe ([`mux_h1.c#L5530-L5550`][mux-h1-c-l5530-l5550]), and is opt-in through `option splice-auto` ([`configuration.txt#L12654-L12673`][configuration-txt-l12654-l12673]). An HTTP/2 zero-copy path once looped and was _"exploited in the wild in 2024"_ ([CVE-2024-45506][cve-45506]).
- **Concurrency follows load.** With `rq-load`, new HTTP/2 connections are offered fewer streams, by the square of the overload ratio ([`mux_h2.c#L876-L890`][mux-h2-c-l876-l890]).

No benchmark numbers are given here, because none was run for HAProxy in this survey.

---

## Lessons for `sparkles:http`

1. **Give HTTP/1 and HTTP/2 one message type, and give that type one validating constructor.** HTX shows the gain: rules, retries and pooling exist once. The CVEs of 2021 show the condition. Name, value, method, scheme, path and authority should be checked in the constructor, for the strictest grammar any codec writes.
2. **Store offsets, and hand out borrowed slices with a scope the compiler checks.** The pointer-refresh fixes are what `scope` and `return ref` under DIP1000 can reject. Better still, make a parsed head immutable and build a changed one in a new buffer.
3. **Make packed fields unrepresentable when out of range.** An `Expected`-returning constructor is the only way to create a block descriptor. The same applies to lengths that sum: [CVE-2026-55203][cve-55203] is a 16-bit length plus padding that wrapped to zero in the FastCGI mux.
4. **Express reuse safety as a property of the request, not a mode.** For a client library the questions behind `safe` and `aggressive` become: can this request be replayed (method, body, caller's permission), and has this connection proven that it survives idling? If neither holds, open a new connection. Retry only when no response byte arrived.
5. **Close half of the surplus per interval** is a better default pool policy than a fixed idle limit, and it is deterministic under `TestClock`.
6. **Write down what the pool key covers.** Server name, address, TLS configuration and proxy at least: the key must contain everything that changes what the peer sees or what was verified.
7. **Count occupied fibers and buffers, not open streams.** For the server, admission waits until a request fiber has really ended. In a structured-concurrency design cancellation takes time, so the gap between the two counts can be longer than in HAProxy.
8. **Adopt the glitch counter with a non-zero default,** with the two-step reaction. On a client the graceful step is "stop using this connection for new requests".
9. **Derive HTTP/2 windows from a buffer budget.** One buffer guaranteed per stream, the rest shared among streams that are receiving. The advertised window is then a promise that memory exists.
10. **Swap, do not copy.** Owned buffers that move into a `send` and come back suit HAProxy's exchange trick exactly. Leave headroom of 9 bytes (HTTP/2) or a chunk header (HTTP/1) before every body buffer. The receive side has the cost noted above: a pending completion pins a buffer, so idle connections need a small one, a provided-buffer group, or a poll first.
11. **Treat "item larger than the empty destination" as an error at once.** This prevents the reserve deadlock and is easy to test in simulation.
12. **Let memory for sending win over memory for receiving** when a budget is exhausted.
13. **Do not migrate connections between loops.** Takeover needs a lock around each thread's own idle list. With one loop per thread and pinned fibers, a per-loop pool is simpler; the cost is a lower reuse rate with many threads, which the manual describes ([`configuration.txt#L5190-L5205`][configuration-txt-l5190-l5205]).
14. **Assertions on network input must end the connection, not the process.** `checked` builds keep `assert` live, so a protocol state that is "impossible" needs an error value.

---

## Strengths

- One internal message format for three wire versions, with an explicit end marker and a separate type for tunnelled bytes.
- Strict framing rules with a named, documented and logged list of exceptions.
- A manual that explains connection reuse in terms of who is able to retry.
- Resource-based stream accounting, in place years before rapid reset.
- A graduated reaction to misbehaviour that tolerates clumsy clients.
- Written threat model, core rules and per-commit explanations of every security fix.

## Weaknesses

- The protective knobs for HTTP/2 (glitches, resets per wake-up, total streams, frames per wake-up) are all off by default.
- No timeout has a default value.
- HTX inherits C pointers into a buffer that moves; the bug class is still active.
- `BUG_ON` checks on paths reachable from the network turned several logic errors of 2026 into process crashes.
- Bare LF is accepted, and no hardening profile rejects it.
- No stream priorities, neither RFC 7540 nor RFC 9218.

## Key design decisions and trade-offs

| Decision                                              | Rationale                                          | Trade-off                                                                    |
| ----------------------------------------------------- | -------------------------------------------------- | ---------------------------------------------------------------------------- |
| HTX between protocol muxes                            | One parse per side; any version to any version     | Loses the accidental second validation; one more format to defend            |
| Message in one 16 KiB buffer                          | Bounded memory per message; buffers can be swapped | Heads over 15 KiB are refused; defragmentation moves data                    |
| Bit-packed block descriptors                          | 8 bytes per header                                 | Length overflow became CVE-2021-40346                                        |
| Reparse from the start instead of saving parser state | At most two passes, almost no state                | A slow client can make the head be scanned twice                             |
| `safe` reuse by default                               | Never puts an unprepared client's request at risk  | One extra server connection per new client session                           |
| Idle connections shared by takeover                   | Fewer server connections, higher reuse             | Locks and migration of timers, tasks and TLS state                           |
| Adaptive purge instead of an idle timeout             | Follows load without tuning                        | Harder to predict; may outlive the server's own idle limit                   |
| Blocking the demux as backpressure                    | Simple, bounded                                    | One stream can stall the connection if window and buffer accounting disagree |
| Glitch counter                                        | One mechanism for unknown future abuses            | Off by default; thresholds are guesses                                       |
| HPACK encoder without a dynamic table                 | No encoder state, no size-update handling          | More bytes on the wire                                                       |

---

## Sources

- [haproxy/haproxy][repo] at commit `a70b65ade6dc`: configuration manual, HTX API, core principles, threat model, changelog and source
- Security fixes: [CVE-2021-40346][fix-40346], [CVE-2021-39241][fix-method], [CVE-2020-11100][fix-11100], [CVE-2023-25725][fix-25725], [CVE-2023-40225][fix-40225], [CVE-2026-145758][fix-trailers]
- [HAProxy November 2026 CVE security bulletin][nov-2026] and [HAProxy on rapid reset][rapid-reset]
- RFC 9112 sections [2.2][rfc9112-2.2] and [6.1][rfc9112-6.1]; RFC 9113 [section 6.8][rfc9113-6.8]
- Related pages: [nginx](./nginx.md) · [H2O](./h2o.md) · [Envoy](./envoy.md) · [HTTP/1 parsing](./http1-parsing.md) · [HPACK](./hpack.md) · [Client policy](./client-policy.md) · [Security](./security.md)

> Two notes on the CVE records. For CVE-2026-110353 the NVD entry links a commit about the HTTP/2 preface, not about `PING`; the matching changelog line is _"mux-h2: properly handle short reads on PING frames"_ ([`CHANGELOG#L1277`][changelog-l1277]), and the present code has the check ([`mux_h2.c#L3171-L3175`][mux-h2-c-l3171-l3175]). For CVE-2026-110354 it links the 2024 commit that introduced draining, not a fix.

<!-- References -->

[repo]: https://github.com/haproxy/haproxy/tree/a70b65ade6dce414de684b04a53d1cff3920d320
[rapid-reset]: https://www.haproxy.com/blog/haproxy-is-not-affected-by-the-http-2-rapid-reset-attack-cve-2023-44487
[nov-2026]: https://www.haproxy.com/blog/november-2026-cve-security-bulletin
[drain]: https://github.com/haproxy/haproxy/commit/077906da140a35873bf451d7e9f67646c9f37c81
[fix-40346]: https://github.com/haproxy/haproxy/commit/3b69886f7dcc3cfb3d166309018e6cfec9ce2c95
[fix-method]: https://github.com/haproxy/haproxy/commit/89265224d314a056d77d974284802c1b8a0dc97f
[fix-host]: https://github.com/haproxy/haproxy/commit/b5d2b9e154d78e4075db163826c5e0f6d31b2ab1
[fix-11100]: https://github.com/haproxy/haproxy/commit/5dfc5d5cd0d2128d77253ead3acf03a421ab5b88
[fix-25725]: https://git.haproxy.org/?p=haproxy-2.7.git;a=commit;h=a0e561ad7f29ed50c473f5a9da664267b60d1112
[fix-40225]: https://github.com/haproxy/haproxy/commit/6492f1f29d738457ea9f382aca54537f35f9d856
[fix-trailers]: https://github.com/haproxy/haproxy/commit/3db16867932cc06fb62de2fca724959ee36ecc2f
[cve-11100]: https://www.cve.org/CVERecord?id=CVE-2020-11100
[cve-39240]: https://www.cve.org/CVERecord?id=CVE-2021-39240
[cve-39241]: https://www.cve.org/CVERecord?id=CVE-2021-39241
[cve-39242]: https://www.cve.org/CVERecord?id=CVE-2021-39242
[cve-40346]: https://www.cve.org/CVERecord?id=CVE-2021-40346
[cve-25725]: https://www.cve.org/CVERecord?id=CVE-2023-25725
[cve-40225]: https://www.cve.org/CVERecord?id=CVE-2023-40225
[cve-45539]: https://www.cve.org/CVERecord?id=CVE-2023-45539
[cve-45506]: https://www.cve.org/CVERecord?id=CVE-2024-45506
[cve-55203]: https://www.cve.org/CVERecord?id=CVE-2026-55203
[cve-90678]: https://www.cve.org/CVERecord?id=CVE-2026-90678
[cve-110353]: https://www.cve.org/CVERecord?id=CVE-2026-110353
[cve-110354]: https://www.cve.org/CVERecord?id=CVE-2026-110354
[cve-145758]: https://www.cve.org/CVERecord?id=CVE-2026-145758
[cve-145759]: https://www.cve.org/CVERecord?id=CVE-2026-145759
[cve-155440]: https://www.cve.org/CVERecord?id=CVE-2026-155440
[rfc9112-2.2]: https://www.rfc-editor.org/rfc/rfc9112#section-2.2
[rfc9112-6.1]: https://www.rfc-editor.org/rfc/rfc9112#section-6.1
[rfc9113-6.8]: https://www.rfc-editor.org/rfc/rfc9113#section-6.8
[license]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/LICENSE
[configuration-txt]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt
[htx-api-txt]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/api/htx-api.txt
[version]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/VERSION
[changelog-l4]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/CHANGELOG#L4
[ev-epoll-c]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/ev_epoll.c
[configuration-txt-l10862-l10866]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L10862-L10866
[core-principles-txt-l128-l135]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/core-principles.txt#L128-L135
[htx-api-txt-l18-l30]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/api/htx-api.txt#L18-L30
[htx-t-h-l30-l89]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/htx-t.h#L30-L89
[htx-t-h-l222-l227]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/htx-t.h#L222-L227
[htx-t-h-l205-l217]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/htx-t.h#L205-L217
[htx-api-txt-l227-l231]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/api/htx-api.txt#L227-L231
[htx-api-txt-l233-l238]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/api/htx-api.txt#L233-L238
[htx-api-txt-l244-l246]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/api/htx-api.txt#L244-L246
[changelog-l6-l23]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/CHANGELOG#L6-L23
[mux-h1-c-l4437-l4440]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L4437-L4440
[mux-h1-c-l4446-l4447]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L4446-L4447
[core-principles-txt-l107-l110]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/core-principles.txt#L107-L110
[h1-c-l381-l389]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L381-L389
[h1-c-l394-l402]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L394-L402
[h1-c-l1209-l1217]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L1209-L1217
[h1-c-l564-l572]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L564-L572
[h1-c-l946-l964]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L946-L964
[h1-c-l664-l666]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L664-L666
[h1-c-l991-l993]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L991-L993
[h1-h-l483-l488]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/h1.h#L483-L488
[h1-c-l886-l891]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L886-L891
[h1-c-l877-l882]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L877-L882
[h1-c-l970-l983]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L970-L983
[h1-c-l923-l935]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L923-L935
[h1-c-l1375-l1389]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L1375-L1389
[h1-c-l1390-l1393]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L1390-L1393
[h1-c-l75-l103]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L75-L103
[mux-h1-c-l2193-l2208]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L2193-L2208
[http-c-l788-l878]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/http.c#L788-L878
[h1-h-l456-l462]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/h1.h#L456-L462
[h1-c-l1155-l1169]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L1155-L1169
[h1-c-l1332-l1344]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L1332-L1344
[h1-h-l457-l460]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/h1.h#L457-L460
[h1-c-l25-l29]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1.c#L25-L29
[configuration-txt-l10874-l10911]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L10874-L10911
[configuration-txt-l10913-l10915]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L10913-L10915
[configuration-txt-l10917-l10920]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L10917-L10920
[mux-h2-c-l6447-l6511]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6447-L6511
[mux-h2-c-l6713-l6717]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6713-L6717
[mux-h2-c-l6724-l6735]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6724-L6735
[mux-h2-c-l6602-l6608]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6602-L6608
[mux-h2-c-l6641-l6647]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6641-L6647
[hpack-tbl-t-h-l32-l84]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/hpack-tbl-t.h#L32-L84
[hpack-enc-c-l141-l210]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/hpack-enc.c#L141-L210
[h2-c-l357-l413]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h2.c#L357-L413
[h2-c-l484-l493]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h2.c#L484-L493
[h2-c-l443-l470]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h2.c#L443-L470
[mux-h2-c-l6685-l6690]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6685-L6690
[mux-h2-c-l474-l479]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L474-L479
[mux-h2-c-l3280-l3347]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L3280-L3347
[configuration-txt-l4906-l4918]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4906-L4918
[mux-h2-t-h-l195]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/mux_h2-t.h#L195
[mux-h2-c-l7800-l7807]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L7800-L7807
[mux-h2-c-l99-l101]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L99-L101
[mux-h2-c-l5099-l5105]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L5099-L5105
[mux-h2-c-l8548-l8561]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L8548-L8561
[mux-h2-c-l6530-l6531]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6530-L6531
[mux-h2-c-l1252-l1257]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L1252-L1257
[mux-h2-c-l3812-l3814]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L3812-L3814
[mux-h2-c-l6083-l6088]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6083-L6088
[configuration-txt-l18358-l18363]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L18358-L18363
[configuration-txt-l4922-l4938]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4922-L4938
[configuration-txt-l19676-l19689]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L19676-L19689
[configuration-txt-l21352-l21356]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L21352-L21356
[configuration-txt-l21163-l21170]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L21163-L21170
[configuration-txt-l21347-l21352]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L21347-L21352
[connection-c-l470-l477]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/connection.c#L470-L477
[configuration-txt-l6163-l6176]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L6163-L6176
[configuration-txt-l5207-l5216]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5207-L5216
[configuration-txt-l18932-l18937]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L18932-L18937
[ssl-sock-c-l6415-l6436]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/ssl_sock.c#L6415-L6436
[configuration-txt-l9975-l9983]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L9975-L9983
[configuration-txt-l9989-l10036]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L9989-L10036
[http-ana-c-l1821-l1833]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/http_ana.c#L1821-L1833
[backend-c-l1735-l1742]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/backend.c#L1735-L1742
[mux-h1-c-l1318]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L1318
[mux-h1-c-l1379]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L1379
[mux-h2-c-l6034]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L6034
[configuration-txt-l10007-l10012]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L10007-L10012
[backend-c-l1435-l1441]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/backend.c#L1435-L1441
[configuration-txt-l10038-l10043]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L10038-L10043
[mux-h1-c-l1327-l1338]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L1327-L1338
[mux-h1-c-l1375-l1377]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L1375-L1377
[server-c-l2995-l2996]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/server.c#L2995-L2996
[server-c-l8457-l8478]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/server.c#L8457-L8478
[configuration-txt-l5568-l5581]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5568-L5581
[configuration-txt-l20161-l20172]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L20161-L20172
[backend-c-l1364-l1405]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/backend.c#L1364-L1405
[mux-h1-c-l6275-l6319]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L6275-L6319
[backend-c-l1318-l1323]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/backend.c#L1318-L1323
[configuration-txt-l20944-l20953]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L20944-L20953
[sock-inet-c-l489-l525]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/sock_inet.c#L489-L525
[configuration-txt-l15768-l15785]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15768-L15785
[configuration-txt-l15926]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15926
[configuration-txt-l15750]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15750
[configuration-txt-l15889-l15909]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15889-L15909
[configuration-txt-l15811-l15828]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15811-L15828
[configuration-txt-l15692-l15700]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15692-L15700
[configuration-txt-l15966-l15972]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15966-L15972
[configuration-txt-l15732-l15735]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15732-L15735
[configuration-txt-l15892-l15896]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15892-L15896
[configuration-txt-l15709-l15716]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15709-L15716
[configuration-txt-l15868-l15871]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L15868-L15871
[mux-h2-c-l1050-l1073]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L1050-L1073
[defaults-h-l289]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L289
[configuration-txt-l13359-l13367]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L13359-L13367
[configuration-txt-l13463]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L13463
[configuration-txt-l13442-l13445]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L13442-L13445
[configuration-txt-l13460-l13461]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L13460-L13461
[backend-c-l2925-l2949]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/backend.c#L2925-L2949
[mux-h2-c-l5538-l5549]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L5538-L5549
[configuration-txt-l2398-l2411]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L2398-L2411
[configuration-txt-l3069-l3079]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L3069-L3079
[mux-h2-c-l3945-l3958]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L3945-L3958
[defaults-h-l80-l82]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L80-L82
[core-principles-txt-l39-l43]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/core-principles.txt#L39-L43
[defaults-h-l76-l79]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L76-L79
[defaults-h-l93-l96]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L93-L96
[configuration-txt-l4590-l4611]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4590-L4611
[dynbuf-t-h-l56-l86]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/dynbuf-t.h#L56-L86
[dynbuf-h-l125-l146]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/dynbuf.h#L125-L146
[configuration-txt-l4548-l4560]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4548-L4560
[mux-h2-t-h-l48-l49]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/mux_h2-t.h#L48-L49
[defaults-h-l74-l96]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L74-L96
[h1-htx-c-l188-l197]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h1_htx.c#L188-L197
[defaults-h-l153-l157]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L153-L157
[configuration-txt-l5169-l5174]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5169-L5174
[htx-t-h-l229-l236]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/htx-t.h#L229-L236
[mux-h2-c-l502-l504]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L502-L504
[mux-h2-c-l2280-l2286]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L2280-L2286
[configuration-txt-l5098-l5109]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5098-L5109
[configuration-txt-l5136-l5143]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5136-L5143
[configuration-txt-l5091-l5096]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5091-L5096
[configuration-txt-l5041-l5074]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5041-L5074
[configuration-txt-l5029-l5039]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5029-L5039
[mux-h2-c-l495-l496]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L495-L496
[mux-h1-c-l90-l91]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L90-L91
[configuration-txt-l4579-l4583]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4579-L4583
[mux-h2-c-l2482-l2485]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L2482-L2485
[mux-h2-c-l1882-l1887]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L1882-L1887
[mux-h2-c-l1893-l1920]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L1893-L1920
[configuration-txt-l4783-l4798]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4783-L4798
[configuration-txt-l4952-l4962]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4952-L4962
[http-t-h-l240-l264]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/http-t.h#L240-L264
[configuration-txt-l35261-l35289]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L35261-L35289
[configuration-txt-l35317-l35336]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L35317-L35336
[threat-model-txt-l66-l85]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/threat-model.txt#L66-L85
[threat-model-txt-l90-l93]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/internals/threat-model.txt#L90-L93
[mux-h2-c-l5157-l5168]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L5157-L5168
[mux-h1-c-l4418-l4423]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L4418-L4423
[mux-h2-c-l7816-l7894]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L7816-L7894
[mux-h2-c-l7838-l7850]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L7838-L7850
[mux-h1-c-l4390-l4410]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L4390-L4410
[mux-h1-c-l5530-l5550]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h1.c#L5530-L5550
[configuration-txt-l12654-l12673]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L12654-L12673
[mux-h2-c-l876-l890]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L876-L890
[configuration-txt-l5190-l5205]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5190-L5205
[changelog-l1277]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/CHANGELOG#L1277
[mux-h2-c-l3171-l3175]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L3171-L3175
