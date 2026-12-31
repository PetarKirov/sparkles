# Security

What an attacker does to an HTTP/1.1 and HTTP/2 client or server, which rule or limit stops it, and how to test that it does.

| Field           | Value                                                                                                                                                                                                             |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Scope           | An origin server and a client library; gateway problems where a library makes them possible. Not covered: TLS internals ([TLS](./tls.md)), URL and address policy ([client policy](./client-policy.md))           |
| Normative text  | [RFC 9110][r9110], [RFC 9112][r9112], [RFC 9113][r9113], [RFC 7541][r7541]                                                                                                                                        |
| Evidence        | CVE entries read at the [NVD][nvd] or at the vendor, the source of ten implementations, PortSwigger research up to August 2026                                                                                    |
| Companion pages | [Conformance suites](./conformance-suites.md), [HTTP/1.1 parsing](./http1-parsing.md), [HPACK](./hpack.md), [client policy](./client-policy.md), and the "Limits & hardening" section of each implementation page |

**Last reviewed:** December 30, 2026

---

## What the evidence says, in short

- **Framing errors are never recoverable.** Every desync technique since 2004 needs one party that repairs or ignores something. A message whose length has two readings must end the connection, in both roles.
- **A limit must be in the unit of the cost.** The large HTTP/2 incidents of 2024 to 2026 passed through limits that existed: bytes were counted and frames cost, decoded bytes were counted and entries cost, encoded bytes were counted and decoded bytes cost.
- **A stream slot must be held until the work ends, not until the stream is closed.** Rapid Reset and MadeYouReset are the same bug seen from two sides.
- **Memory multiplied by time.** The HTTP/2 Bomb of June 2026 combines two known attacks: cheap headers, and a closed flow-control window that keeps them alive. A cap on either alone is insufficient.
- **A deadline that progress resets is not a deadline.**
- **The client needs the same limits as the server.** In 2026 most of the new client advisories are server limits that had not been applied to responses.
- **Reuse is the dangerous optimisation.** curl's largest advisory category is a connection reused for a request that it did not fit.

---

## Threat model

| Party                             | Trusted for                                              | Not trusted for                                                                                    |
| --------------------------------- | -------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| Client of our server              | nothing                                                  | sizes, rates, framing, field content, reading its responses                                        |
| Server that our client talks to   | the content of its own resources, after TLS verification | sizes, rates, framing, `Location`, `Set-Cookie`, encodings, number of 1xx responses                |
| Proxy in front of our server      | what the deployment says                                 | parsing as we do. It may forward what we would refuse, and may put several users on one connection |
| Network                           | nothing                                                  | order of data, closure, timing                                                                     |
| The program that uses the library | intent                                                   | CR and LF in values, a `Host` made from user input, credentials after a redirect                   |

HAProxy's threat model says that "in a reverse proxy, servers are trusted, or ejected" ([haproxy](./haproxy.md)). A client library cannot adopt that sentence: a crawler, a webhook sender or a package manager connects to servers chosen by others.

---

## Desynchronisation

Two parsers on one path disagree about where a message ends. The bytes in dispute become the start of the next message. [Concepts](./concepts.md#request-smuggling) has the introduction.

### Request side

The naming is front end, then back end: in CL.TE the front end uses `Content-Length`, the back end `Transfer-Encoding`. A zero means that the party sees no body.

| Class                      | Mechanism                                                                                                                                                | Real cases                                                                                                                                                                         | Rule                                                                                                                 |
| -------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| CL.TE, TE.CL               | Both fields present, each party picks another                                                                                                            | [CVE-2020-7238] (Netty, a space before the field name), [CVE-2019-16276] (Go)                                                                                                      | [§6.1, §6.3][r9112-63]: `Transfer-Encoding` wins, or reject; always close                                            |
| TE.TE                      | One party does not recognise an odd `Transfer-Encoding`                                                                                                  | [CVE-2020-8287] (two lines), [CVE-2022-32213] (Node), [CVE-2022-1705] (Go client), [CVE-2024-6827] (Gunicorn)                                                                      | [§6.3][r9112-63]: if `chunked` is not last, 400 and close                                                            |
| CL.CL                      | Differing, signed, listed or empty lengths                                                                                                               | [CVE-2023-40225] (HAProxy forwarded an empty value), [CVE-2026-1525] (undici sent two)                                                                                             | [§6.3][r9112-63]: unrecoverable, except for a list of identical values                                               |
| CL.0, TE.0                 | The back end ignores the body on some path: a redirect, a static file, a method "without body", an HTTP/1.0 request                                      | [CVE-2025-54142] (Akamai, `OPTIONS`), [CVE-2025-4366] (Pingora, cache hit)                                                                                                         | [§9.3][r9112-93]: read the whole body or close                                                                       |
| 0.CL                       | The front end sees no body and the back end waits for one. Long thought to deadlock; an early response of the back end, then a second desync, exploit it | [2025 research][ps-die]                                                                                                                                                            | As above, and no response before the framing is settled                                                              |
| `Expect`                   | A party mishandles 100-continue: a final response instead of 100, folding, a value such as `y 100-continue`                                              | [CVE-2025-32094] (Akamai), [CVE-2024-24791] (Go's client left an unusable connection)                                                                                              | [RFC 9110 §10.1.1][r9110-1011]                                                                                       |
| Chunk line terminators     | A bare LF or CR ends the chunk-size line, or an extension, for one party only                                                                            | [CVE-2025-22871] (Go), [CVE-2025-43859] (h11), [CVE-2024-52304] (aiohttp), [CVE-2024-53868] (Traffic Server), [CVE-2025-4600] (Google's load balancer), [CVE-2025-55315] (Kestrel) | [§7.1][r9112-71]: CRLF only. [Erratum 7633][errata7633] confirms that the tolerance for bare LF does not extend here |
| Chunk data and trailers    | Chunk size differs from the data; trailers not parsed                                                                                                    | [CVE-2025-66373] (Akamai), [CVE-2025-53643] (aiohttp)                                                                                                                              | The CRLF after the data is checked, not skipped                                                                      |
| Header section end         | `\r\n\rX`, NUL or an empty name ends the section for one party                                                                                           | [CVE-2025-23167], [CVE-2022-35256] (Node), [CVE-2023-25725] (HAProxy)                                                                                                              | [§5][r9112-5]: exact grammar                                                                                         |
| Whitespace and folding     | A leading space, a space before the colon, folded lines                                                                                                  | [CVE-2024-27982] (Node)                                                                                                                                                            | [§5.1][r9112-51]: 400. [§5.2][r9112-52]: 400 or unfold                                                               |
| Upgrade and CONNECT        | Bytes after an upgrade request are passed through before the 101                                                                                         | [CVE-2026-2833] (Pingora), [CVE-2026-73548] (Envoy)                                                                                                                                | [Upgrade](./concepts.md#upgrade-and-connect): the protocol changes at the 101, not at the request                    |
| Unread body after an error | The handler aborts, the rest of the body is parsed as a request                                                                                          | [CVE-2026-88092] ([Kestrel](./dotnet.md))                                                                                                                                          | [§9.3][r9112-93]                                                                                                     |
| Connection state           | A proxy checks `Host` only for the first request of a connection                                                                                         | [2022 research][ps-browser]                                                                                                                                                        | Every request is validated and routed alone                                                                          |
| Client-side desync         | A CL.0 server and a browser as the attacker's instrument; no proxy needed                                                                                | [2022 research][ps-browser]                                                                                                                                                        | The same rule makes a lone origin safe                                                                               |

Three results of the last two years change what a new parser should do.

1. **Chunk extensions need their full grammar.** Accepting any byte up to the next CRLF was the common shortcut, since a recipient must ignore unknown extensions. The [2025 work on chunk lines][funky] shows four variants in which one party ends the line at a different place. Netty then needed a [second fix](./java.md), because the end of the line was found inside a quoted value. Parse the extension by its grammar, reject on error, and drop the result.
2. **Request and response parsers must not share rules.** "Servers are using shared code to parse both requests and responses" ([PortSwigger, August 2026][ps-ai]). A request with `Content-Type: multipart/byteranges` was treated as having no body on more than 200 sites, because an old rule for _responses_ says that this type delimits itself. Sharing scanners is safe. Sharing the function that answers "how long is the body" is not: give it the role as a compile-time parameter, and give the two roles separate tests.
3. **Method decides less than people assume.** The same paper recommends an allow-list of methods and a second one of methods that may have a body, and [last year's][ps-die] recommends refusing bodies on `GET`, `HEAD` and `OPTIONS`. RFC 9110 permits such bodies. For a server: frame them exactly, drain or close, and offer refusal as an option.

**Position.** One function, total over the header section, returns `none`, `length(n)`, `chunked` or `error`. It refuses both fields together, any `Transfer-Encoding` other than a single `chunked`, any `Transfer-Encoding` in HTTP/1.0, and any `Content-Length` that is not one run of digits or a list of equal ones. Every error answers 400 and closes. No option relaxes it. The details per input are in [HTTP/1.1 parsing](./http1-parsing.md).

**Test.** The vectors named in [conformance suites](./conformance-suites.md#vectors-worth-vendoring), and one property: for any byte string, if our parser accepts it, llhttp in strict mode and h11 accept it with the same body.

### Response side

| Class                         | Mechanism                                                                                                            | Rule                                                                                                                           |
| ----------------------------- | -------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| Response splitting            | An application writes CR LF into a field; the rest is a second response                                              | "restricting the output of header fields to APIs that filter for bad octets" ([§11.1][r9112-111])                              |
| Response queue poisoning      | A smuggled complete request yields one response too many; from then on, every user gets the answer meant for another | A client "MUST NOT consider that data to be a valid response" when nothing is outstanding, and SHOULD close ([§9.2][r9112-92]) |
| Response to an unsent request | The server writes into an idle pooled connection; the next request reads it as its answer                            | Same. Check for readable data when a connection leaves the pool **and** when it returns                                        |
| Wrong body length             | HEAD, 1xx, 204, 304 and 2xx to CONNECT have no body, whatever the fields say                                         | [§6.3][r9112-63] rules 1 and 2. The parser needs the request                                                                   |
| Trailing bytes                | More data than `Content-Length`                                                                                      | "MUST NOT process, cache, or forward such extra data as a separate response" ([§6.3][r9112-63])                                |
| Conflicting framing           | As on the request side                                                                                               | Close the connection and fail the exchange                                                                                     |

"Your proxy needs a reference to the request object just to read the correct number of response bytes" ([2025][ps-die]) is also true of a client. The response decoder must be constructed with the method of the request, and a queue of outstanding requests must exist before the first byte is parsed. An interim response does not consume an entry of that queue; Netty's client once did that and [mispaired responses](./java.md).

Attackers have become better at the race that made queue poisoning unreliable. Many front ends discard a second response that arrives together with the first. The "dangling byte" technique of 2026 smuggles a request that lacks one byte, so that the second response is produced only when the victim's request arrives ([source][ps-ai]). Consequence for a client: noticing surplus data in the same read is a useful check and not a sufficient one. The connection must also be watched while it is idle. With a completion-based loop that is cheap: keep one receive posted on every idle connection, and treat any completion, data or end, as the end of that connection.

### Injection through our own encoder

| Input                        | Attack                                                                       | Real case                                                  | Defence                                                                      |
| ---------------------------- | ---------------------------------------------------------------------------- | ---------------------------------------------------------- | ---------------------------------------------------------------------------- |
| Field value with CR, LF, NUL | Header injection, splitting, a second request                                | [CVE-2023-25690] (httpd rewrite rules)                     | Refuse at the serializer. [RFC 9110 §5.5][r9110-55]                          |
| Method, target               | `GET / HTTP/1.1\r\n…` in a path                                              | [undici](./javascript.md)                                  | Same check, stricter set: no space, no control byte                          |
| `Host` from a user           | Extra headers or requests                                                    | [CVE-2023-29406] (Go)                                      | Take the authority from the parsed URL                                       |
| Reason phrase, content type  | Splitting                                                                    | present in [`sparkles:http`](./sparkles-baseline.md) today | Same check                                                                   |
| A length or version echoed   | Status line injection                                                        | [2026 research][ps-ai]                                     | Generate, never echo                                                         |
| User's own framing fields    | Two lengths                                                                  | [CVE-2026-1525] (undici, names in different case)          | The library owns `Content-Length`, `Transfer-Encoding`, `Connection`, `Host` |
| Frame length                 | A body over 16 MiB overflows the 24-bit length; the rest is parsed as frames | [CVE-2026-42926] (nginx)                                   | Split, and make the narrow integer a type with a checked constructor         |

A single injected header is worth more than it was. PortSwigger's 2026 papers turn one CR LF into request splitting that a victim's browser can trigger and spread ([August][ps-crlf]), and list what an injected response field does by itself, from session fixation to a reporting policy that outlives the page ([December][ps-rhi]).

Validation belongs in the serializer, not in the constructor of a header object. Netty checked the URI in the constructor and not in the setter ([java](./java.md)).

### Between HTTP/2 and HTTP/1.1

Relevant as soon as one semantic layer serves both protocols, even without a proxy, because an application may forward what it receives.

| Problem                                 | Real case                                                                               | Rule                                                                                                                       |
| --------------------------------------- | --------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| H2.CL, H2.TE                            | [CVE-2021-21295] (Netty), [CVE-2026-58150] (Traffic Server accepts `transfer-encoding`) | A `content-length` that differs from the `DATA` total is malformed ([§8.1.1][r9113-811]); `transfer-encoding` is forbidden |
| CR, LF, NUL, colon in names/values      | [CVE-2026-70188] (Kestrel: trailers and values from the dynamic table)                  | Mandatory minimum in [§8.2.1][r9113-821]                                                                                   |
| Space or absolute URL in pseudo-headers | HAProxy, [three CVEs of 2021](./haproxy.md)                                             | "Simple concatenation is not secure unless the input values are fully validated" ([§10.3][r9113-103])                      |
| `:authority` and `host` differ          | [CVE-2026-105298] (Pingora: filters saw one, the upstream the other)                    | SHOULD be malformed ([§8.3.1][r9113-831]). Expose one authority                                                            |

Moving to HTTP/2 upstream removes the class; moving only the front adds it: downgrading "is even more dangerous than using HTTP/1.1 end to end" ([PortSwigger, 2025][ps-die]).

---

## Exhaustion over HTTP/2

[RFC 9113 §10.5][r9113-105] warned in general terms: "An endpoint that doesn't monitor use of these features exposes itself to a risk of denial of service."

| Attack                                  | What it does                                                                                                                                       | Real cases                                                                                                                                                     | Unit to limit                                                                    |
| --------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| Data dribble                            | Large responses taken in tiny window steps                                                                                                         | [CVE-2019-9511]                                                                                                                                                | Bytes and frames queued; small-window writes                                     |
| Ping, settings flood                    | Each frame needs a reply; the peer does not read                                                                                                   | [CVE-2019-9512], [CVE-2019-9515]; [CVE-2026-143856] (Mint: a blocking reply also defeats the caller's timeout)                                                 | Replies queued                                                                   |
| Large `SETTINGS`                        | 2,400 entries per frame                                                                                                                            | [CVE-2020-11080]                                                                                                                                               | Entries per frame                                                                |
| Resource loop                           | Reordering of the priority tree                                                                                                                    | [CVE-2019-9513]                                                                                                                                                | Do not build the tree                                                            |
| Reset flood                             | Invalid requests make the server send resets                                                                                                       | [CVE-2019-9514]                                                                                                                                                | Replies queued; resets sent                                                      |
| Rapid Reset                             | Open and cancel at once. The stream limit is never reached, the work is started                                                                    | [CVE-2023-44487]                                                                                                                                               | **Work in progress**, not open streams                                           |
| MadeYouReset                            | The client makes the _server_ reset by a protocol error on a valid stream; the work goes on                                                        | [CVE-2025-8671], [CVE-2025-48989], [CVE-2025-55163]                                                                                                            | Same. [Six triggers][myr] are known, among them a zero `WINDOW_UPDATE`           |
| Internal buffering                      | HTTP/2 window open, TCP window closed                                                                                                              | [CVE-2019-9517]                                                                                                                                                | Bytes accepted from the application and not yet sent                             |
| Empty frames                            | Frames without content or end                                                                                                                      | [CVE-2019-9518]; h2 again in [2026](./hyper.md)                                                                                                                | Frames without progress                                                          |
| Tiny frames                             | One octet per `DATA` frame, stored as one list element                                                                                             | [CVE-2026-116078] (Bandit), [CVE-2026-84304] (gRPC-Go)                                                                                                         | Overhead per frame counted as if it were data                                    |
| Empty header names                      | Allocation per zero-length field                                                                                                                   | [CVE-2019-9516]                                                                                                                                                | Fields                                                                           |
| `CONTINUATION` flood                    | A header block without end; no request is ever logged                                                                                              | [CVE-2023-45288] (Go), [CVE-2024-28182] (nghttp2), [CVE-2024-27316] (httpd), [CVE-2024-30255] and [CVE-2024-27919] (Envoy), [CVE-2024-31309], [CVE-2024-24549] | Encoded bytes **and** frames                                                     |
| Zero-length `CONTINUATION`              | Passes a limit in bytes                                                                                                                            | [CVE-2026-33871] (Netty), [CVE-2026-59246] (Mint, client)                                                                                                      | Frames                                                                           |
| HPACK bomb                              | One octet refers to a 4 KiB entry                                                                                                                  | [CVE-2016-6581]; [CVE-2026-91043] (Mint limited the encoded size; about 256 KB became 1 GB)                                                                    | Decoded bytes, while decoding                                                    |
| HTTP/2 Bomb                             | One octet refers to an almost _empty_ entry; the cost is the bookkeeping. `cookie` crumbs escape the field count. A zero window keeps it all alive | [CVE-2026-49975] (httpd), [CVE-2026-47774] (Envoy), [CVE-2026-105297] (Pingora), [CVE-2026-54340] (H2O)                                                        | Decoded bytes with 32 per field, fields **before** crumbs are joined, stream age |
| Table games                             | Queued size updates; an encoder table chosen by the peer                                                                                           | [CVE-2026-142450] (Netty), [CVE-2026-110499] (Bandit)                                                                                                          | At most two updates per block; our own cap on the encoder                        |
| Zero-window stall                       | The response never leaves                                                                                                                          | [CVE-2026-44909] (Proxygen), [CVE-2026-59173] (Traffic Server), [CVE-2026-59762] (BIG-IP): [VU#885548][vu]                                                     | Time a stream may be blocked, in total                                           |
| Window trickle                          | A few octets of window restart the timer                                                                                                           | [CVE-2026-105659], [CVE-2026-115269] (Bandit)                                                                                                                  | Same: total, not since the last progress                                         |
| Frame checked after buffering           | A length of 16 MiB is awaited before the check                                                                                                     | [CVE-2026-42788] (Bandit), [CVE-2026-92103] (Mint)                                                                                                             | Check the 9-octet header on arrival                                              |
| Truncated frame                         | The handler loops on a short `PING`                                                                                                                | [CVE-2026-110353] (HAProxy)                                                                                                                                    | One completeness check before dispatch                                           |
| Peer setting that breaks every response | A tiny `MAX_HEADER_LIST_SIZE` makes each response fail after the work                                                                              | [CVE-2026-50560] (Netty)                                                                                                                                       | It is advice; ignore it or refuse early                                          |

### Reset accounting

The sequence of fixes for one idea is instructive. In 2019 the queue of outgoing resets was limited. In 2023 resets _received_ were counted. In 2025 the server was made to send them, and resets _sent_ were counted. Netty's third variant in 2026 needed neither. Each fix named a frame; the resource was the handler still running.

A server on structured concurrency can bound the resource itself. The slot in `MAX_CONCURRENT_STREAMS` is released when the request's scope has ended, not when the stream closes; a cancelled handler that is slow to stop occupies its slot. New `HEADERS` beyond the limit are refused with `REFUSED_STREAM`, which costs one frame, and refusals draw on the misbehaviour budget below. hyper's author reports that the library was ["negligably affected"][hyper-myr] by MadeYouReset, because a reset cancels the handler at once.

### The HTTP/2 Bomb in numbers

Published amplification and time to fill the memory of the test machine ([Calif, June 2026][bomb]):

| Server              | Ratio    | Result          |
| ------------------- | -------- | --------------- |
| Envoy 1.37.2        | ~5,700:1 | ~32 GB in ~10 s |
| Apache httpd 2.4.67 | ~4,000:1 | ~32 GB in ~18 s |
| nginx 1.29.7        | ~70:1    | ~32 GB in ~45 s |
| IIS, Windows 2025   | ~68:1    | 64 GB in ~45 s  |

The ratio is a property of the data structure. A list of fields as two slices into one arena costs a fixed 16 to 32 octets per entry, and an indexed field that is already in the dynamic table costs nothing but the entry. Libraries often leave the limit on the count to the application, and Pingora inherited [16 MiB](./hyper.md) from a dependency. For us the limit is on by default and stated in our own code.

### One budget for odd behaviour

HAProxy counts "glitches", h2o keeps a budget that good requests refill, nghttp2 has a rate limiter, Envoy has a separate counter per frame type. The refilled budget has the best properties for a library: no clock, no rate to tune, and it scales with use. A connection starts with a number of tokens; an odd event costs one; a request that completes normally returns one, up to the start value; at zero the connection is closed with `ENHANCE_YOUR_CALM` after a `GOAWAY`. H2O instead [delays](./h2o.md#the-reset-budget), which keeps clumsy clients working at the price of a timer.

Odd events: a reset received before the response started, a reset or refusal we sent, an empty or tiny `DATA` without end, an empty `CONTINUATION`, `PRIORITY`, `SETTINGS` after the first, a `PING` while another is unanswered, a window update on a closed stream.

---

## Slow peers

| Attack           | Mechanism                                                    | Real cases                                                       | Defence                                     |
| ---------------- | ------------------------------------------------------------ | ---------------------------------------------------------------- | ------------------------------------------- |
| Slow head        | A header line every few seconds                              | [CVE-2007-6750] (Slowloris)                                      | One deadline for the whole head             |
| Slow body        | One octet at a time                                          | [CVE-2018-17189]                                                 | A minimum rate after a grace period         |
| Slow read        | The response is not taken                                    | the zero-window row above                                        | A deadline on writes and on blocked streams |
| Rate evasion     | Many slow streams share a connection that is fast on average | [CVE-2026-133296] ([Kestrel](./dotnet.md))                       | Measure per stream                          |
| Quadratic rescan | Small pieces make the parser start again each time           | [Mint](./sans-io.md), and [our parser](./http1-parsing.md) today | Keep the scan position                      |

nginx restarts its body timer at each read, so a client that sends one octet every 59 s keeps a request open ([nginx](./nginx.md)). Kestrel's 240 octets per second after 5 s is the best default found. With structured deadlines the scope of the timer is explicit: one around the head, one around the exchange, and a rate check on a coarse tick. No timer is moved forward by a read.

---

## Hostile servers

What a malicious or compromised server can do to a client. Only the resource is new, not the mechanism.

| Attack                                 | Real cases                                                                                                           | Defence                                                                       |
| -------------------------------------- | -------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| Endless headers                        | [CVE-2023-38039] (curl), [CVE-2026-55951] (Erlang httpc), [CVE-2026-43973] (gun)                                     | Bytes and fields for the whole exchange                                       |
| A part outside the limit               | [CVE-2026-82728] (Mint: status line, chunk extensions), [CVE-2026-58229] (Mint: headers and trailers)                | One budget, charged where bytes enter                                         |
| Endless 1xx                            | [CVE-2026-144881] (Mint: each 1xx reset the size count)                                                              | A count, and one header budget for all of them together                       |
| 103 or 1xx with side effects           | [CVE-2026-92390] (curl)                                                                                              | An interim response never touches the state of the final one                  |
| `CONTINUATION` flood on responses      | [CVE-2026-49754], [CVE-2026-59246] (Mint)                                                                            | As for a server                                                               |
| Promise flood                          | [CVE-2026-48862] (Mint, push enabled by default), [CVE-2024-2398] (curl)                                             | `ENABLE_PUSH = 0`; then a promise is a connection error ([§6.5.2][r9113-652]) |
| Other server-only frames               | [CVE-2026-48619] (Node, `ORIGIN` flood)                                                                              | Skip unknown frames without storing them, and count them                      |
| Zero streams, then `GOAWAY`            | [CVE-2026-137987] (undici reconnected thousands of times for one request)                                            | Every reconnect charges the attempt budget                                    |
| Decompression bomb                     | [CVE-2025-66471] (urllib3), [CVE-2026-142228] (httpx), [CVE-2025-69223] (aiohttp)                                    | [Output limit](./client-policy.md#content-decoding), written in bounded steps |
| Chain of encodings                     | [CVE-2022-32206], [CVE-2023-23916] (curl: first unlimited, then limited per header line), [CVE-2025-66418] (urllib3) | One coding                                                                    |
| Endless redirects                      | —                                                                                                                    | [A count](./client-policy.md#redirects), and one deadline for the chain       |
| Cookie overflow                        | [CVE-2022-32205] (curl: the stored cookies break later requests, also to other hosts)                                | Limits when storing                                                           |
| Amplification by chunk framing         | [CVE-2023-39326] (Go)                                                                                                | Framing overhead charged                                                      |
| A small slice that pins a large buffer | [CVE-2026-140329] (Mint, fragments), [CVE-2026-144493] (table entries)                                               | **Copy what outlives the receive buffer**                                     |
| Reset during an upload                 | [CVE-2026-92392] (curl, use after free)                                                                              | The buffer belongs to the operation until its completion                      |
| Stream identifiers run out             | —                                                                                                                    | Stop at 2^31 − 1 and open a connection ([§5.1.1][r9113-511])                  |

The pinning rows deserve attention in this project. Owned-buffer receives and zero-copy parsing invite a design in which a header value is a slice of the receive buffer. A 65-octet value then keeps 16 KiB alive, and every limit on header bytes is wrong by that factor. Header bytes, pending fragments and table entries should be copied into an arena whose size is the limit.

---

## Credentials, reuse and coalescing

| Failure                                                           | Real cases                                                                                                                            | Rule                                                                                                              |
| ----------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| Redirect keeps credentials                                        | [CVE-2022-27774], [CVE-2022-27776] (curl: other port or protocol), [CVE-2023-45289] (Go), [CVE-2025-4673] (Go, `Proxy-Authorization`) | Bound to scheme, host and port                                                                                    |
| Restored after leaving                                            | [CVE-2024-45336] (Go: a to b to b again)                                                                                              | Once dropped, stay dropped                                                                                        |
| Second source of credentials                                      | [CVE-2024-11053], [CVE-2025-0167], [CVE-2026-3783] (curl and `.netrc`)                                                                | Resolve credentials per hop, from the origin alone                                                                |
| Connection reused under another identity                          | [CVE-2026-1965], [CVE-2026-5545] (curl, Negotiate), [CVE-2026-3784] (proxy credentials)                                               | Authentication state of the connection is in the pool key, or such a connection is not pooled                     |
| Reused under other TLS settings                                   | [CVE-2022-27782] (curl)                                                                                                               | Every option that affects verification is in the key                                                              |
| [Coalescing](./concepts.md#connection-coalescing) without a check | [CVE-2026-65325] (Traffic Server)                                                                                                     | The certificate MUST satisfy the checks for the new host ([§9.1.1][r9113-911]); on 421, retry on a new connection |
| Cookie scope                                                      | [CVE-2023-46218], [CVE-2026-8924] (curl: case, trailing dot), [CVE-2026-80255] (a tab hid `Secure`)                                   | Normalise the host once, before the lookup                                                                        |

curl's [classification](./curl.md) counts 31 advisories of the pool type, 14 of them in 2026. The usual cause is an option added later and not compared. In D the match can be generated: derive the key from the configuration structure with reflection, and require an explicit marker for any field that is _not_ part of it, so that forgetting is a compile error.

---

## Truncation

TCP closure is not authenticated. A response delimited by close is complete "only if a valid closure alert has been received" ([§9.8][r9112-98]). A `Content-Length` or chunked body that ends early is incomplete, always ([§6.3][r9112-63]).

- Report a body end as one of _complete_, _truncated_, or _ended by close without an alert_, and make the last two errors by default. Many servers omit the alert, so the third needs an option for close-delimited bodies.
- The chunk of size zero is not the end; the CRLF after the trailers is. A client that stops at `0\r\n` has unread bytes on a connection it is about to reuse.
- HTTP/2: the end is `END_STREAM`. A `content-length` that differs from the sum is malformed ([§8.1.1][r9113-811]).

See [TLS](./tls.md) for how each library reports the alert.

---

## Integers, tables, complexity

| Class                     | Real cases                                                                                                                               | Defence                                                                                                       |
| ------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| Wrap-around of a length   | hyper's [chunk size](./hyper.md), Netty's [chunk size](./java.md)                                                                        | Test before the multiplication, not the sign afterwards                                                       |
| Truncation after a check  | An HPACK index checked in 64 bits and stored in 32 ([envoy](./envoy.md))                                                                 | One integer type from parser to use                                                                           |
| Packed fields             | [CVE-2021-40346] (HAProxy: an 8-bit name length)                                                                                         | A constructor that can fail                                                                                   |
| Window arithmetic         | [CVE-2026-123007] (nginx: a refund on cancellation passed 2^31 − 1)                                                                      | One function changes a window; signed 64-bit inside                                                           |
| Unbounded digits          | [CVE-2026-113436] (Bandit), [CVE-2026-142018] (Mint), [CVE-2026-58226] (hpax, HPACK integers)                                            | Stop at the width of the type                                                                                 |
| General number parsers    | A leading `+`: CVE-2026-49753 ([Mint](./sans-io.md)), CVE-2021-32715 ([hyper](./hyper.md))                                               | Digits only                                                                                                   |
| Quadratic checks          | [CVE-2019-15226] (Envoy summed all headers after each one), [CVE-2026-108529] (Bandit), [CVE-2026-139970] (hpax encoder)                 | Running totals                                                                                                |
| Hash flooding             | Named in [HAProxy's threat model](./haproxy.md); reported for a header-key cache in Go ([CVE-2022-41717], growth rather than collisions) | No hash table keyed by the peer. A linear scan over at most 128 short names, or a perfect hash of known names |
| Limit state lost on error | [CVE-2026-111103] (Bandit: an exception restored the older counters)                                                                     | Counters change in place, before anything can fail                                                            |

---

## Side channels

- **Compression of secrets.** [CRIME][CVE-2012-4929] and [BREACH][CVE-2013-3587] recover a secret that is compressed together with chosen text. RFC 9113 says that implementations "MUST NOT compress content that includes both confidential and attacker-controlled data" on a secure channel unless they use separate dictionaries ([§10.6][r9113-106]). A library cannot know; so a server must never compress by default, and the documentation of the option must say this.
- **HPACK.** The table has no substring matching, so guesses must hit a whole value. `Authorization`, `Proxy-Authorization` and short cookies are to be sent [never-indexed][r7541-713], and a value received that way must be forwarded that way. The `Request` type therefore needs one "sensitive" bit per field, which also drives redaction in logs. See [HPACK](./hpack.md#never-indexed-literals).
- **Shared tables.** Requests of different users on one connection share the encoder's table. A gateway built on the client pool should be able to turn indexing off, or keep pools apart.
- **Comparison of secrets** in constant time is a task for the application. The library compares none.

## Logs

- Escape control characters and non-ASCII bytes in every field that reaches a log: a request target with an LF writes a second log entry. RFC 9110 calls log data confidential and advises to purge user data as early as possible ([§17.8][r9110-178]).
- Redact `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`, user information in URLs, and the query unless enabled.
- Rejected input must be logged. A `CONTINUATION` flood never completes a request, so an access log written at the end shows nothing. Count reasons for closure per connection; HAProxy names each glitch.

---

## Rules for the design

1. **Errors in framing are terminal**, typed, and cannot be turned off. There is one parser, with no lenient mode for lengths, chunk lines or names.
2. **Role is a compile-time parameter** of the framing decision.
3. **Every limit counts at the entrance**: before the allocation, before the copy, before the frame is complete.
4. **Every frame costs something.** Charge a fixed overhead per frame, field and chunk, in addition to its bytes.
5. **One table of limits for both roles**, as a structure with defaults, checked by one test per row. A limit without a test does not exist.
6. **Slots follow work.** A stream, a connection and a buffer return when the operation that uses them has completed.
7. **Deadlines are absolute.** Progress never extends one. A minimum rate complements them.
8. **A connection is reused only after a positive proof**: message complete by framing, no surplus octet, body sent in full, no `close`, no error, protocol unchanged. Everything else closes. The decision is made once, at the end of the exchange.
9. **Copy into bounded arenas** whatever outlives the receive buffer.
10. **Never wait for the peer in order to answer the peer.** Replies to `PING`, `SETTINGS` and errors have reserved slots, and if these are full the connection closes.
11. **Do not implement what is not needed**: priority trees, push, h2c upgrade, `Transfer-Encoding: gzip`, folding, chunk extension semantics.

---

## Limits and defaults

Values read in the source; the links are to the definitions. "Candidate" is a proposal for the specification, with the reason after the table. Ordered by what an attacker gains if the row is missing.

| #   | Limit                                       | Servers and proxies                                                                                                                                                      | Clients and libraries                                                                                                         | Candidate: server                              | Candidate: client     |
| --- | ------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------- | --------------------- |
| 1   | Header section, decoded, all of it          | HAProxy [15 KiB][ha-head]; nginx [4 × 8 KiB][ngx-large]; Kestrel [32 KiB][k-limits]; Envoy [60 KiB][lim-hdr]; H2O and hyper [408 KiB][h2o-max]; Go [1 MiB][go-maxheader] | curl [300 KiB][c-maxresp]; .NET [64 KiB][c-defaults]; Go [10 MiB][go-respheader]; h2 [16 MiB][h2-16m]; nghttp2 [none][ng-hls] | 32 KiB                                         | 64 KiB                |
| 2   | Fields, cookie crumbs included              | Envoy, Kestrel, hyper, H2O [100][lim-hdr]; HAProxy [101][ha-count]; Go [500][go-valuecount]; nginx [1000][ngx-maxheaders]                                                | curl [5,000][c-maxresp]; nghttp2 leaves it to the application                                                                 | 128                                            | 256                   |
| 3   | Time for the head                           | nginx [60 s][ngx-headto]; Kestrel [30 s][k-limits]; hyper [30 s][hy-hrt]                                                                                                 | none in curl, Go                                                                                                              | 30 s                                           | the caller's deadline |
| 4   | Handlers running per connection             | Go, [bounded, queue at four times that][go-sched]                                                                                                                        | —                                                                                                                             | equal to row 5, held until the scope ends      | —                     |
| 5   | HTTP/2 concurrent streams                   | H2O, HAProxy, Kestrel, Pingora [100][ha-streams]; nginx [128][ngx-streams]; hyper [200][h2s-defaults]; Envoy [1024][h2-limits]                                           | nghttp2 [unlimited][ng-limits]                                                                                                | 100                                            | 100 until told        |
| 6   | Misbehaviour budget                         | H2O [100, refilled][h2o-budget]; HAProxy [off][ha-glitch]; h2 [20 and 1024][h2-const]; Envoy [per type][pc-inbound]                                                      | nghttp2 [10,000, 330/s][ng-limits]                                                                                            | 100, refilled by completed requests            | same                  |
| 7   | Blocked on flow control, total              | nginx [60 s between writes][ngx-bodyto]                                                                                                                                  | —                                                                                                                             | 30 s per stream, plus row 13                   | the caller's deadline |
| 8   | `CONTINUATION` frames per block             | Envoy [512][h2-cont]                                                                                                                                                     | nghttp2 [8][ng-limits]; h2 [from the header limit][h2-contmax]                                                                | 8                                              | 8                     |
| 9   | Encoded header block                        | nginx, as decoded                                                                                                                                                        | —                                                                                                                             | as row 1; beyond it, close                     | same                  |
| 10  | Replies queued (`PING`, `SETTINGS`, resets) | Envoy [1000][h2-limits]                                                                                                                                                  | nghttp2 [1000][ng-limits]; .NET [1000][c-queued]                                                                              | 64                                             | 64                    |
| 11  | Entries per `SETTINGS`                      | —                                                                                                                                                                        | nghttp2 [32][ng-maxset]                                                                                                       | 32                                             | 32                    |
| 12  | HPACK table, decoder and encoder            | HAProxy, H2O, Envoy [4096][ha-hpack]                                                                                                                                     | —                                                                                                                             | 4096 both, two updates per block               | same                  |
| 13  | Minimum body rate                           | Kestrel [240 B/s after 5 s][k-minrate]                                                                                                                                   | —                                                                                                                             | 240 B/s after 5 s, per stream, both directions | off, with an option   |
| 14  | Chunk framing overhead                      | nginx [8 × data + 8 MiB in total][ngx-chunk]; Go [16 B + 2 × data, 16 KiB excess][go-excess]                                                                             | hyper [16 KiB of extensions per body][dec-limit]                                                                              | Go's rule, and 256 B per chunk line            | same                  |
| 15  | Trailers                                    | —                                                                                                                                                                        | curl [4 KiB][c-dynbuf]; hyper [16 KiB][dec-limit]                                                                             | 8 KiB and 32 fields, not merged                | same                  |
| 16  | Request body                                | nginx [1 MiB][ngx-body]; Kestrel [30 MB][k-limits]; H2O [1 GiB][h2o-body]                                                                                                | —                                                                                                                             | the handler's argument; no silent default      | the caller's argument |
| 17  | Interim responses                           | H2O as a client [10][h2o-1xx]                                                                                                                                            | JDK [8](./java.md)                                                                                                            | —                                              | 8, sharing row 1      |
| 18  | Decompressed size, codings                  | —                                                                                                                                                                        | curl [no size limit, 5 codings][c-ce-max]                                                                                     | not offered                                    | mandatory argument; 1 |
| 19  | Redirects                                   | —                                                                                                                                                                        | curl [30][c-redirs]; Go [10][go-redirects]; .NET [50][c-defaults]                                                             | —                                              | off; 10 when on       |
| 20  | Digits in `Content-Length`                  | —                                                                                                                                                                        | —                                                                                                                             | 19, value at most 2^63 − 1                     | same                  |
| 21  | Idle connection                             | nginx [75 s][ngx-keepalive]; Kestrel [130 s][k-limits]                                                                                                                   | Go [90 s][go-idle]; .NET [60 s][c-defaults]                                                                                   | 75 s                                           | 60 s                  |
| 22  | Unread body drained before reuse            | nginx [30 s, 5 s idle][ngx-keepalive]                                                                                                                                    | .NET [1 MiB, 2 s][c-defaults]                                                                                                 | 64 KiB, 2 s, otherwise close                   | same                  |

Reasons for the less obvious candidates:

- **Row 1.** 32 KiB is Kestrel's value and nginx's total. RFC 9110 requires a 4xx for what is over the limit ([§5.4][r9110-54]); dropping fields would itself be a smuggling risk. On HTTP/2, decode to the end to keep the table correct, discard, answer 431; past row 9, close. The advertised `SETTINGS_MAX_HEADER_LIST_SIZE` is the enforced number.
- **Row 2.** The current parser stops at 32. Counting crumbs means that a browser with many cookies needs more than 100; 128 is a guess that must be checked with real traffic.
- **Row 8.** At 16 KiB per frame, two frames suffice for row 1. Eight allows for peers that split oddly.
- **Row 10.** nghttp2 calls its 1,000 "arbitrary, but safe". An honest peer has very few outstanding. Fixed slots make the row an array and not a queue.
- **Row 13.** Off for clients, because a long poll is legitimate; there the deadline belongs to the caller.
- **Row 20.** Leading zeros are legal, so `000…05` with 20 digits is refused although valid. Nobody sends it.

### Order of work

1. Framing decision, terminal errors, and body drain or close (rules 1, 2, 8). Without them nothing else matters, and the present code has none of the three: see the [baseline probe](./conformance-suites.md#the-parser-alone).
2. Rows 1 to 3 and 21, for HTTP/1.1.
3. Validation in the serializer.
4. For the client: request-aware response framing, idle watch, surplus check, pool key.
5. With HTTP/2 from the first commit, not later: rows 4 to 12.
6. Rows 13 to 20.

---

## Claims that do not hold

- _"HTTP/2 is immune to smuggling."_ Only end to end. A front end that speaks HTTP/2 and an HTTP/1.1 back end add translation errors to the old ones.
- _"0.CL cannot be exploited."_ It was [exploited in 2025][ps-die].
- _"A bare LF is always allowed."_ RFC 9112 §2.2 allows it for the start-line and fields. The [proposal][errata7633] to extend it to chunk framing was rejected.
- _"`SETTINGS_MAX_CONCURRENT_STREAMS` limits the work."_ It limits open streams, and a reset closes one.
- _"A header size limit stops header attacks."_ The Bomb, zero-length `CONTINUATION` and pinned buffers all pass one.
- _"The new HTTP/2 stalls are a flaw of the protocol."_ CERT's note records the working group's view that they are matters of implementation ([VU#885548][vu]).
- _"Set a read timeout against slow clients."_ Per read, it is what the slow client is written for.

## Open questions

1. Does the server refuse a body on `GET`, `HEAD` and `OPTIONS` by default? It follows the current advice and contradicts RFC 9110; some search APIs send `GET` with a body.
2. Is a field count of 128 enough for HTTP/2 browsers with crumbled cookies?
3. At an empty budget: close, as proposed, or delay, as H2O does? Closing punishes all users behind a shared proxy connection.
4. Who measures row 13 in the event loop: a coarse tick per worker over all connections, or a timer per stream?
5. Should `Connection: close` be the default for a server behind an HTTP/1.1 proxy? PortSwigger recommends to disable upstream reuse; the cost has not been measured here.

## Not verified

- CVE-2026-63078 (Apache Traffic Server, reported in [August 2026][ps-ai]) had no NVD record on the review date.
- For CVE-2026-59173 the CERT note and the NVD entry name different fixed versions of the 9.x series.
- Figures in the Bomb table are the discoverers' own and were not reproduced.
- F5's and Microsoft's advisories describe effects, not mechanisms; the classification of CVE-2025-55315, CVE-2026-59762 and CVE-2026-88092 rests on the CERT note, on [the source](./dotnet.md) or on the researchers' text.
- Candidate limits are proposals. None has been tested against traffic.

<!-- References -->

[bomb]: https://calif.io/research/http2-bomb
[c-ce-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/content_encoding.c#L56-L62
[c-defaults]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/Common/src/System/Net/Http/HttpHandlerDefaults.cs#L15-L31
[c-dynbuf]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/curlx/dynbuf.h#L62-L83
[c-maxresp]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.h#L153-L161
[c-queued]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http2Connection.cs#L78-L80
[c-redirs]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L364
[CVE-2007-6750]: https://nvd.nist.gov/vuln/detail/CVE-2007-6750
[CVE-2012-4929]: https://nvd.nist.gov/vuln/detail/CVE-2012-4929
[CVE-2013-3587]: https://nvd.nist.gov/vuln/detail/CVE-2013-3587
[CVE-2016-6581]: https://nvd.nist.gov/vuln/detail/CVE-2016-6581
[CVE-2018-17189]: https://nvd.nist.gov/vuln/detail/CVE-2018-17189
[CVE-2019-15226]: https://nvd.nist.gov/vuln/detail/CVE-2019-15226
[CVE-2019-16276]: https://nvd.nist.gov/vuln/detail/CVE-2019-16276
[CVE-2019-9511]: https://nvd.nist.gov/vuln/detail/CVE-2019-9511
[CVE-2019-9512]: https://nvd.nist.gov/vuln/detail/CVE-2019-9512
[CVE-2019-9513]: https://nvd.nist.gov/vuln/detail/CVE-2019-9513
[CVE-2019-9514]: https://nvd.nist.gov/vuln/detail/CVE-2019-9514
[CVE-2019-9515]: https://nvd.nist.gov/vuln/detail/CVE-2019-9515
[CVE-2019-9516]: https://nvd.nist.gov/vuln/detail/CVE-2019-9516
[CVE-2019-9517]: https://nvd.nist.gov/vuln/detail/CVE-2019-9517
[CVE-2019-9518]: https://nvd.nist.gov/vuln/detail/CVE-2019-9518
[CVE-2020-11080]: https://nvd.nist.gov/vuln/detail/CVE-2020-11080
[CVE-2020-7238]: https://nvd.nist.gov/vuln/detail/CVE-2020-7238
[CVE-2020-8287]: https://nvd.nist.gov/vuln/detail/CVE-2020-8287
[CVE-2021-21295]: https://nvd.nist.gov/vuln/detail/CVE-2021-21295
[CVE-2021-40346]: https://nvd.nist.gov/vuln/detail/CVE-2021-40346
[CVE-2022-1705]: https://nvd.nist.gov/vuln/detail/CVE-2022-1705
[CVE-2022-27774]: https://curl.se/docs/CVE-2022-27774.html
[CVE-2022-27776]: https://curl.se/docs/CVE-2022-27776.html
[CVE-2022-27782]: https://curl.se/docs/CVE-2022-27782.html
[CVE-2022-32205]: https://curl.se/docs/CVE-2022-32205.html
[CVE-2022-32206]: https://curl.se/docs/CVE-2022-32206.html
[CVE-2022-32213]: https://nvd.nist.gov/vuln/detail/CVE-2022-32213
[CVE-2022-35256]: https://nvd.nist.gov/vuln/detail/CVE-2022-35256
[CVE-2022-41717]: https://nvd.nist.gov/vuln/detail/CVE-2022-41717
[CVE-2023-23916]: https://curl.se/docs/CVE-2023-23916.html
[CVE-2023-25690]: https://nvd.nist.gov/vuln/detail/CVE-2023-25690
[CVE-2023-25725]: https://nvd.nist.gov/vuln/detail/CVE-2023-25725
[CVE-2023-29406]: https://nvd.nist.gov/vuln/detail/CVE-2023-29406
[CVE-2023-38039]: https://curl.se/docs/CVE-2023-38039.html
[CVE-2023-39326]: https://nvd.nist.gov/vuln/detail/CVE-2023-39326
[CVE-2023-40225]: https://nvd.nist.gov/vuln/detail/CVE-2023-40225
[CVE-2023-44487]: https://nvd.nist.gov/vuln/detail/CVE-2023-44487
[CVE-2023-45288]: https://nvd.nist.gov/vuln/detail/CVE-2023-45288
[CVE-2023-45289]: https://nvd.nist.gov/vuln/detail/CVE-2023-45289
[CVE-2023-46218]: https://curl.se/docs/CVE-2023-46218.html
[CVE-2024-11053]: https://curl.se/docs/CVE-2024-11053.html
[CVE-2024-2398]: https://curl.se/docs/CVE-2024-2398.html
[CVE-2024-24549]: https://nvd.nist.gov/vuln/detail/CVE-2024-24549
[CVE-2024-24791]: https://nvd.nist.gov/vuln/detail/CVE-2024-24791
[CVE-2024-27316]: https://nvd.nist.gov/vuln/detail/CVE-2024-27316
[CVE-2024-27919]: https://nvd.nist.gov/vuln/detail/CVE-2024-27919
[CVE-2024-27982]: https://nvd.nist.gov/vuln/detail/CVE-2024-27982
[CVE-2024-28182]: https://nvd.nist.gov/vuln/detail/CVE-2024-28182
[CVE-2024-30255]: https://nvd.nist.gov/vuln/detail/CVE-2024-30255
[CVE-2024-31309]: https://nvd.nist.gov/vuln/detail/CVE-2024-31309
[CVE-2024-45336]: https://nvd.nist.gov/vuln/detail/CVE-2024-45336
[CVE-2024-52304]: https://nvd.nist.gov/vuln/detail/CVE-2024-52304
[CVE-2024-53868]: https://nvd.nist.gov/vuln/detail/CVE-2024-53868
[CVE-2024-6827]: https://nvd.nist.gov/vuln/detail/CVE-2024-6827
[CVE-2025-0167]: https://curl.se/docs/CVE-2025-0167.html
[CVE-2025-22871]: https://nvd.nist.gov/vuln/detail/CVE-2025-22871
[CVE-2025-23167]: https://nvd.nist.gov/vuln/detail/CVE-2025-23167
[CVE-2025-32094]: https://nvd.nist.gov/vuln/detail/CVE-2025-32094
[CVE-2025-4366]: https://nvd.nist.gov/vuln/detail/CVE-2025-4366
[CVE-2025-43859]: https://nvd.nist.gov/vuln/detail/CVE-2025-43859
[CVE-2025-4600]: https://nvd.nist.gov/vuln/detail/CVE-2025-4600
[CVE-2025-4673]: https://nvd.nist.gov/vuln/detail/CVE-2025-4673
[CVE-2025-48989]: https://nvd.nist.gov/vuln/detail/CVE-2025-48989
[CVE-2025-53643]: https://nvd.nist.gov/vuln/detail/CVE-2025-53643
[CVE-2025-54142]: https://nvd.nist.gov/vuln/detail/CVE-2025-54142
[CVE-2025-55163]: https://nvd.nist.gov/vuln/detail/CVE-2025-55163
[CVE-2025-55315]: https://nvd.nist.gov/vuln/detail/CVE-2025-55315
[CVE-2025-66373]: https://nvd.nist.gov/vuln/detail/CVE-2025-66373
[CVE-2025-66418]: https://nvd.nist.gov/vuln/detail/CVE-2025-66418
[CVE-2025-66471]: https://nvd.nist.gov/vuln/detail/CVE-2025-66471
[CVE-2025-69223]: https://nvd.nist.gov/vuln/detail/CVE-2025-69223
[CVE-2025-8671]: https://nvd.nist.gov/vuln/detail/CVE-2025-8671
[CVE-2026-105297]: https://nvd.nist.gov/vuln/detail/CVE-2026-105297
[CVE-2026-105298]: https://nvd.nist.gov/vuln/detail/CVE-2026-105298
[CVE-2026-105659]: https://nvd.nist.gov/vuln/detail/CVE-2026-105659
[CVE-2026-108529]: https://nvd.nist.gov/vuln/detail/CVE-2026-108529
[CVE-2026-110353]: https://nvd.nist.gov/vuln/detail/CVE-2026-110353
[CVE-2026-110499]: https://nvd.nist.gov/vuln/detail/CVE-2026-110499
[CVE-2026-111103]: https://nvd.nist.gov/vuln/detail/CVE-2026-111103
[CVE-2026-113436]: https://nvd.nist.gov/vuln/detail/CVE-2026-113436
[CVE-2026-115269]: https://nvd.nist.gov/vuln/detail/CVE-2026-115269
[CVE-2026-116078]: https://nvd.nist.gov/vuln/detail/CVE-2026-116078
[CVE-2026-123007]: https://nvd.nist.gov/vuln/detail/CVE-2026-123007
[CVE-2026-133296]: https://nvd.nist.gov/vuln/detail/CVE-2026-133296
[CVE-2026-137987]: https://nvd.nist.gov/vuln/detail/CVE-2026-137987
[CVE-2026-139970]: https://nvd.nist.gov/vuln/detail/CVE-2026-139970
[CVE-2026-140329]: https://nvd.nist.gov/vuln/detail/CVE-2026-140329
[CVE-2026-142018]: https://nvd.nist.gov/vuln/detail/CVE-2026-142018
[CVE-2026-142228]: https://nvd.nist.gov/vuln/detail/CVE-2026-142228
[CVE-2026-142450]: https://nvd.nist.gov/vuln/detail/CVE-2026-142450
[CVE-2026-143856]: https://nvd.nist.gov/vuln/detail/CVE-2026-143856
[CVE-2026-144493]: https://nvd.nist.gov/vuln/detail/CVE-2026-144493
[CVE-2026-144881]: https://nvd.nist.gov/vuln/detail/CVE-2026-144881
[CVE-2026-1525]: https://nvd.nist.gov/vuln/detail/CVE-2026-1525
[CVE-2026-1965]: https://curl.se/docs/CVE-2026-1965.html
[CVE-2026-2833]: https://nvd.nist.gov/vuln/detail/CVE-2026-2833
[CVE-2026-33871]: https://nvd.nist.gov/vuln/detail/CVE-2026-33871
[CVE-2026-3783]: https://curl.se/docs/CVE-2026-3783.html
[CVE-2026-3784]: https://curl.se/docs/CVE-2026-3784.html
[CVE-2026-42788]: https://nvd.nist.gov/vuln/detail/CVE-2026-42788
[CVE-2026-42926]: https://nvd.nist.gov/vuln/detail/CVE-2026-42926
[CVE-2026-43973]: https://nvd.nist.gov/vuln/detail/CVE-2026-43973
[CVE-2026-44909]: https://nvd.nist.gov/vuln/detail/CVE-2026-44909
[CVE-2026-47774]: https://nvd.nist.gov/vuln/detail/CVE-2026-47774
[CVE-2026-48619]: https://nvd.nist.gov/vuln/detail/CVE-2026-48619
[CVE-2026-48862]: https://nvd.nist.gov/vuln/detail/CVE-2026-48862
[CVE-2026-49754]: https://nvd.nist.gov/vuln/detail/CVE-2026-49754
[CVE-2026-49975]: https://nvd.nist.gov/vuln/detail/CVE-2026-49975
[CVE-2026-50560]: https://nvd.nist.gov/vuln/detail/CVE-2026-50560
[CVE-2026-54340]: https://nvd.nist.gov/vuln/detail/CVE-2026-54340
[CVE-2026-5545]: https://curl.se/docs/CVE-2026-5545.html
[CVE-2026-55951]: https://nvd.nist.gov/vuln/detail/CVE-2026-55951
[CVE-2026-58150]: https://nvd.nist.gov/vuln/detail/CVE-2026-58150
[CVE-2026-58226]: https://nvd.nist.gov/vuln/detail/CVE-2026-58226
[CVE-2026-58229]: https://nvd.nist.gov/vuln/detail/CVE-2026-58229
[CVE-2026-59173]: https://nvd.nist.gov/vuln/detail/CVE-2026-59173
[CVE-2026-59246]: https://nvd.nist.gov/vuln/detail/CVE-2026-59246
[CVE-2026-59762]: https://nvd.nist.gov/vuln/detail/CVE-2026-59762
[CVE-2026-65325]: https://nvd.nist.gov/vuln/detail/CVE-2026-65325
[CVE-2026-70188]: https://nvd.nist.gov/vuln/detail/CVE-2026-70188
[CVE-2026-73548]: https://nvd.nist.gov/vuln/detail/CVE-2026-73548
[CVE-2026-80255]: https://curl.se/docs/CVE-2026-80255.html
[CVE-2026-82728]: https://nvd.nist.gov/vuln/detail/CVE-2026-82728
[CVE-2026-84304]: https://nvd.nist.gov/vuln/detail/CVE-2026-84304
[CVE-2026-88092]: https://nvd.nist.gov/vuln/detail/CVE-2026-88092
[CVE-2026-8924]: https://curl.se/docs/CVE-2026-8924.html
[CVE-2026-91043]: https://nvd.nist.gov/vuln/detail/CVE-2026-91043
[CVE-2026-92103]: https://nvd.nist.gov/vuln/detail/CVE-2026-92103
[CVE-2026-92390]: https://curl.se/docs/CVE-2026-92390.html
[CVE-2026-92392]: https://curl.se/docs/CVE-2026-92392.html
[dec-limit]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L17-L25
[errata7633]: https://www.rfc-editor.org/errata/eid7633
[funky]: https://w4ke.info/2025/06/18/funky-chunks.html
[go-excess]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/chunked.go#L63-L82
[go-idle]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L55
[go-maxheader]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1019-L1045
[go-redirects]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/client.go#L839
[go-respheader]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L327-L332
[go-sched]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/http2/server.go#L2553-L2572
[go-valuecount]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1024-L1027
[h2-16m]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_read.rs#L22
[h2-const]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/proto/mod.rs#L33-L47
[h2-cont]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/codec_impl.cc#L2318-L2359
[h2-contmax]: https://github.com/hyperium/h2/blob/39a3c7c3fc511db2a402f9c93a4b1877c3cf8933/src/codec/framed_read.rs#L115-L122
[h2-limits]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http_option_limits.h
[h2o-1xx]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/httpclient.h#L42
[h2o-body]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o.h#L70-L87
[h2o-budget]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/http2/connection.c#L337-L352
[h2o-max]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/header.h#L31-L54
[h2s-defaults]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h2/server.rs#L30-L80
[ha-count]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L153-L157
[ha-glitch]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L4952-L4962
[ha-head]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/include/haproxy/defaults.h#L74-L96
[ha-hpack]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/doc/configuration.txt#L5091-L5096
[ha-streams]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/mux_h2.c#L502-L504
[hy-hrt]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/server/conn/http1.rs#L361-L373
[hyper-myr]: https://seanmonstar.com/blog/hyper-http2-didnt-madeyoureset/
[k-limits]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/KestrelServerLimits.cs#L14-L43
[k-minrate]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/KestrelServerLimits.cs#L355-L394
[lim-hdr]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/envoy/http/codec_runtime_overrides.h#L11-L13
[myr]: https://galbarnahum.com/posts/made-you-reset-technical-details
[ng-hls]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.c#L485
[ng-limits]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/nghttp2_session.h#L81-L114
[ng-maxset]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/lib/includes/nghttp2/nghttp2.h#L266
[ngx-body]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3933-L3934
[ngx-bodyto]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3979
[ngx-chunk]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_request_body.c#L1266-L1276
[ngx-headto]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3628-L3629
[ngx-keepalive]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3988-L4003
[ngx-large]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3632-L3634
[ngx-maxheaders]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3643
[ngx-streams]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2_module.c#L346-L347
[nvd]: https://nvd.nist.gov/
[pc-inbound]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/source/common/http/http2/protocol_constraints.cc#L93-L120
[ps-ai]: https://portswigger.net/research/can-ai-do-novel-security-research
[ps-browser]: https://portswigger.net/research/browser-powered-desync-attacks
[ps-crlf]: https://portswigger.net/research/crlf-powered-desync-attacks
[ps-die]: https://portswigger.net/research/http1-must-die
[ps-rhi]: https://portswigger.net/research/response-header-injection
[r7541-713]: https://www.rfc-editor.org/rfc/rfc7541#section-7.1.3
[r7541]: https://www.rfc-editor.org/rfc/rfc7541
[r9110-1011]: https://www.rfc-editor.org/rfc/rfc9110#section-10.1.1
[r9110-178]: https://www.rfc-editor.org/rfc/rfc9110#section-17.8
[r9110-54]: https://www.rfc-editor.org/rfc/rfc9110#section-5.4
[r9110-55]: https://www.rfc-editor.org/rfc/rfc9110#section-5.5
[r9110]: https://www.rfc-editor.org/rfc/rfc9110
[r9112-111]: https://www.rfc-editor.org/rfc/rfc9112#section-11.1
[r9112-51]: https://www.rfc-editor.org/rfc/rfc9112#section-5.1
[r9112-52]: https://www.rfc-editor.org/rfc/rfc9112#section-5.2
[r9112-5]: https://www.rfc-editor.org/rfc/rfc9112#section-5
[r9112-63]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[r9112-71]: https://www.rfc-editor.org/rfc/rfc9112#section-7.1
[r9112-92]: https://www.rfc-editor.org/rfc/rfc9112#section-9.2
[r9112-93]: https://www.rfc-editor.org/rfc/rfc9112#section-9.3
[r9112-98]: https://www.rfc-editor.org/rfc/rfc9112#section-9.8
[r9112]: https://www.rfc-editor.org/rfc/rfc9112
[r9113-103]: https://www.rfc-editor.org/rfc/rfc9113#section-10.3
[r9113-105]: https://www.rfc-editor.org/rfc/rfc9113#section-10.5
[r9113-106]: https://www.rfc-editor.org/rfc/rfc9113#section-10.6
[r9113-511]: https://www.rfc-editor.org/rfc/rfc9113#section-5.1.1
[r9113-652]: https://www.rfc-editor.org/rfc/rfc9113#section-6.5.2
[r9113-811]: https://www.rfc-editor.org/rfc/rfc9113#section-8.1.1
[r9113-821]: https://www.rfc-editor.org/rfc/rfc9113#section-8.2.1
[r9113-831]: https://www.rfc-editor.org/rfc/rfc9113#section-8.3.1
[r9113-911]: https://www.rfc-editor.org/rfc/rfc9113#section-9.1.1
[r9113]: https://www.rfc-editor.org/rfc/rfc9113
[vu]: https://kb.cert.org/vuls/id/885548
