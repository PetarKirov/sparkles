# Client Policy: the Layer Above the Wire

Redirects, retries, cookies, proxies, address checks, decoding, caching and URLs are where an HTTP client decides _who_ gets a request and _how often_, and most client vulnerabilities reviewed for this tree are wrong answers to one of those two questions.

**Last reviewed:** December 30, 2026

The clients compared are curl (`eae1026b`), Go `net/http` (`b51e97ec`), .NET `SocketsHttpHandler` (`9835d335`), reqwest with hyper-util (`eb60d768`, `e391fbb9`) and undici with its `fetch` (`24e27aee`). Their connection layers are described in [curl](./curl.md), [Go](./go.md), [.NET](./dotnet.md), [hyper](./hyper.md) and [JavaScript](./javascript.md). [Security](./security.md) covers attacks on the protocol itself.

---

## Summary of positions

| Topic                                    | Recommended default for `sparkles:http`                                                                                                                       |
| ---------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [Redirects](#redirects)                  | Not followed unless asked. If asked: 10 hops, credentials bound to the first origin, `https` to `http` refused, every hop re-checked                          |
| [Retries](#retries-and-replay)           | Automatic only when the request is provably unprocessed, or replayable and the connection was reused. One attempt. The rest is an opt-in policy with a budget |
| [Cookies](#cookies)                      | No jar by default. An optional jar requires a public suffix list or stores host-only cookies                                                                  |
| [Proxies](#proxies)                      | Explicit configuration. Reading the environment is a separate call                                                                                            |
| [SSRF](#server-side-request-forgery)     | A mandatory address filter hook between resolution and connection; a ready-made "public addresses only" policy                                                |
| [Decoding](#content-decoding)            | Off by default. When on: gzip, br, zstd, one coding, output limit required                                                                                    |
| [Caching](#caching)                      | None. Publish the parsed validators and `Cache-Control`, nothing more                                                                                         |
| [URLs](#url-parsing)                     | One parser; the parsed value, never the string, goes to every later stage                                                                                     |
| [HSTS and HTTPS records](#https-upgrade) | An optional in-memory store; use HTTPS records for ALPN, not as a security signal                                                                             |
| [Observability](#observability)          | Timestamps per phase as a plain struct; hooks as template parameters                                                                                          |

The order in which these run matters as much as each one: **URL parse, policy checks, HSTS upgrade, proxy selection, pool lookup, resolution, address filter, connect, TLS, credentials, send**. A redirect or a retry starts again from the beginning. Several bugs below come from a hop that re-entered in the middle.

---

## Redirects

### Standard

[RFC 9110 §15.4][rfc9110-154] allows a client to follow redirects automatically and tells it to remove header fields that it generated for the old target, naming `Proxy-Authorization`, `Authorization` and `Cookie`, and to _consider_ removing those that the caller added. It says that a client "SHOULD detect and intervene in cyclical redirections". It sets no limit; the note about "a maximum of five" refers to RFC 2068. 301 and 302 _may_ change `POST` to `GET`; 307 and 308 must not change the method; 303 leads to a `GET` or `HEAD`.

RFC 10008 (June 2026) adds `QUERY`, a safe and idempotent method with a body. A 301 or 302 must not turn it into `GET` ([RFC 10008][rfc10008]).

### What clients do

| Client  | Default | Limit                                  | 301/302 rewrite to `GET`                            | "Same origin" test for credentials                                                               | `https` to `http`            |
| ------- | ------- | -------------------------------------- | --------------------------------------------------- | ------------------------------------------------------------------------------------------------ | ---------------------------- |
| curl    | off     | [30][c-redirs]                         | [`POST` only][c-follow]                             | scheme, host and port equal the **first** origin ([code][c-allowed])                             | followed                     |
| Go      | on      | [10][g-limit]                          | [everything except `GET`, `HEAD`, `QUERY`][g-behav] | host equals, or is a **subdomain** of, the first host; scheme and port ignored ([code][g-strip]) | followed, `Referer` dropped  |
| .NET    | on      | [50][n-defaults], then returns the 3xx | [`POST` only][n-redirect] (also 300)                | none: `Authorization` is cleared on **every** redirect ([code][n-redirect])                      | **refused**                  |
| reqwest | on      | [10][r-redirect]                       | [`POST` only][th-redirect]                          | scheme, host and port equal the **previous** hop ([code][r-strip])                               | followed unless `https_only` |
| undici  | opt-in  | caller's value                         | [`POST` only][u-redirect]                           | origin equals the **previous** hop ([code][u-redirect])                                          | followed                     |
| `fetch` | on      | [20][u-fetch]                          | `POST` only                                         | [origin][fetch-redirect] of the previous hop                                                     | followed                     |

Five clients, four definitions of "same". One difference has consequences: **Go forwards credentials from `example.com` to `sub.example.com`, to another port, and from `https` to `http`.** That is documented behaviour. It is also the widest rule in the table.

Comparing with the previous hop is safe only because these clients _remove_ the header permanently. Go recomputed the decision per hop and restored credentials on the way `a` to `b` to `b/2` until [CVE-2024-45336][go-45336].

### What went wrong

| Mistake                                          | Cases                                                                                                                                                                 |
| ------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Port or scheme not part of the comparison        | curl [CVE-2022-27774][cve-27774]; Python Requests [CVE-2018-18074][cve-requests-1]                                                                                    |
| One header forgotten                             | undici [`Cookie`][u-2023-45143] and [`Proxy-Authorization`][u-2024-24758]; follow-redirects [`Proxy-Authorization`][cve-followr]; Go [`Proxy-Authorization`][go-4673] |
| Stripping misses a representation of the headers | undici [CVE-2026-120415][u-120415]: headers given as an array of pairs                                                                                                |
| Credentials reappear on a later hop              | Go [CVE-2024-45336][go-45336]                                                                                                                                         |
| Connection state kept across the hop             | undici [CVE-2026-141996][u-141996]: the TLS `servername` of the first host validated the second host's certificate                                                    |
| Never removed at all                             | urllib3 [CVE-2018-20060][cve-urllib3-1]                                                                                                                               |

### Position

1. **Return the 3xx by default.** A library for services should not leave the requested host without being told to. An SSRF check on the first URL is worthless if redirects are followed silently.
2. When following: limit 10, detect loops, refuse `https` to `http`, and return the last response with a typed reason when the policy stops.
3. **Bind credentials to an origin when they are attached, not when they are stripped.** A `Credential` holds the origin it belongs to; the serializer for a hop emits it only if the origins are equal in scheme, host and port. There is no list of names to forget. For raw headers with sensitive names, use the same comparison against the _first_ origin.
4. Rewrite `POST` to `GET` on 301 and 302, any method but `HEAD` to `GET` on 303, nothing else. Drop the content headers with the body.
5. Require a replayable body for 307 and 308, otherwise return the response, as [Go does][g-behav].
6. Build the next request from the original plus the new URL, not from the previous hop's connection options.

---

## Retries and replay

### Standard

A request can be repeated for one of two reasons, and mixing them up causes duplicate side effects:

1. **It is known not to have been processed.** In HTTP/2, streams above the last identifier in `GOAWAY`, and streams reset with `REFUSED_STREAM`, qualify. Clients may repeat them automatically, "even those with non-idempotent methods" ([RFC 9113 §8.7][rfc9113-87]). A request that never left the process also qualifies.
2. **Repeating it is harmless**, because the method is [idempotent](./concepts.md#safe-and-idempotent-methods) or the application says so. [RFC 9110 §9.2.2][rfc9110-922] forbids automatic retry otherwise, notes that "some clients take a riskier approach", and adds that a client "SHOULD NOT automatically retry a failed automatic retry".

Status codes with their own rules:

| Signal                        | Rule                                                                                                                                                                       |
| ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 421 Misdirected Request       | May be repeated on a different connection, idempotent or not ([§15.5.20][rfc9110-421]). The recovery path for [connection coalescing](./concepts.md#connection-coalescing) |
| 425 Too Early                 | A client that used TLS early data must be able to repeat, and never in early data again ([RFC 8470 §5.2][rfc8470-52])                                                      |
| 503 or 429 with `Retry-After` | A date or a number of seconds ([§10.2.3][rfc9110-1023])                                                                                                                    |
| `HTTP_1_1_REQUIRED`           | Repeat over HTTP/1.1                                                                                                                                                       |

### The stale connection race

A server may close an idle connection at the moment the client writes to it. The client sees a reset and cannot tell whether the request was read. This is the most frequent reason for a transparent retry, and no liveness check closes the window; see [replay and retry](./concepts.md#replay-and-retry).

| Client     | Transparent retry when a _reused_ connection fails before any response byte                                                                                                         | Attempts                    |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------- |
| curl       | **Any method**, including `POST`, if the body can be rewound ([code][c-retry])                                                                                                      | [5][c-retry-max]            |
| Go         | Nothing written: any method. Otherwise `GET`, `HEAD`, `OPTIONS`, `TRACE`, `QUERY`, or an `Idempotency-Key` header; bodies need `GetBody` ([retry][g-retry], [replayable][g-replay]) | 7                           |
| .NET       | Any method, if no request _content_ was started ([code][n-canretry])                                                                                                                | [3][n-retries]              |
| hyper-util | Only if the request was handed back **unsent** ([code][hu-retry])                                                                                                                   | no fixed count              |
| undici     | `GOAWAY` replay and `REFUSED_STREAM` once each ([code][u-h2-replay]); others through an opt-in handler                                                                              | [5][u-retry] in the handler |

Three remarks. Go leaves `PUT` and `DELETE` out of its replayable set although RFC 9110 calls them idempotent. .NET will repeat a body-less `DELETE` or `POST` after its headers were sent. hyper-util's rule is the strictest and needs no knowledge of methods, but it surfaces more stale-connection errors to callers.

Bound every retry. undici reconnected forever for a request held by a peer that advertised zero concurrent streams and closed repeatedly ([CVE-2026-137987][u-137987]). Handlers that _resume_ a broken download with a `Range` request spliced bodies whose length no longer matched the headers already delivered ([CVE-2026-16728][u-16728], [CVE-2026-18540][u-18540]).

None of the five clients handles 425, and only .NET reacts to 421, only for a connection found through `Alt-Svc` ([code][n-421]).

### Policy-level retries

Retrying on status codes and timeouts is a load decision:

| Client                | Backoff                               | Jitter | `Retry-After`                   | Budget                                           |
| --------------------- | ------------------------------------- | ------ | ------------------------------- | ------------------------------------------------ |
| curl tool `--retry`   | 1 s doubling to [600 s][c-tool-retry] | none   | honoured, [capped at 6 h][c-ra] | attempts only                                    |
| undici `RetryHandler` | [500 ms doubling to 30 s][u-retry]    | none   | honoured, capped at 30 s        | attempts only                                    |
| Go (HTTP/2 only)      | [2^(n-1) seconds][g-backoff]          | 10%    | not read                        | 7 tries                                          |
| reqwest `retry`       | none                                  | n/a    | not read                        | [20% extra load][r-budget] over a sliding window |

reqwest is the only one with a retry _budget_, and its documentation gives the reason: disabling it "can make your system more susceptible to retry storms" ([source][r-budget-q]). A per-request limit of three still triples the load on a failing server; a budget caps the added load at a fraction of real traffic.

### Position

- **Built in:** one retry on a different connection when the request is provably unprocessed; one retry after a stale-connection failure when the connection was reused, no response byte arrived, and the request is marked replayable. The default for `replayable` follows the method: safe methods and `QUERY` yes, `PUT` and `DELETE` yes only for an empty or rewindable body, `POST` and `PATCH` no.
- **Make it a value.** Failures report `processed: no | unknown | yes` next to the error. Every caller that wants its own policy needs exactly that fact, and most clients hide it.
- **Opt-in policy object:** full jitter, a cap, `Retry-After` honoured up to that cap, a token budget per destination, and the deadline of the enclosing scope as the outer bound. With virtual time from `TestClock` all of it can be tested without sleeping.
- 421: repeat once on a non-coalesced connection. 425: repeat once after the handshake. Early data stays off in the first version.
- No automatic `Range` resumption.

---

## Cookies

### Standard

[RFC 6265][rfc6265] is still the published standard. Its replacement, `draft-ietf-httpbis-rfc6265bis-22`, was approved and sits in the RFC Editor queue without a number at the time of writing ([tracker][dt-6265bis]). It adds what browsers do: `SameSite`, the `__Host-` and `__Secure-` name prefixes (matched without regard to case), refusal of insecure overwrites of secure cookies, a limit of 4,096 octets for name plus value, and a recommended lifetime cap of 400 days.

`SameSite` is defined relative to the top-level document that caused the request. A library client has none. It can store the attribute and otherwise ignore it; it is not a defence outside a browser.

The **Public Suffix List** is what stops `attacker.co.uk` from setting a cookie for `co.uk`. The [reviewed revision][psl] has 10,637 rules (6,953 in the ICANN section, 3,684 in the private section) in 355,855 bytes, under MPL 2.0. The private section matters: it is what separates tenants of a hosting domain. The list changes constantly, so a copy compiled into a library ages with it.

### What clients do

| Client  | Jar                                  | Suffix check                                                                                | Prefixes                     |
| ------- | ------------------------------------ | ------------------------------------------------------------------------------------------- | ---------------------------- |
| curl    | opt-in                               | [libpsl if built in][c-psl]; otherwise a rule that wants [one inner dot][c-baddomain]       | [enforced][c-prefix]         |
| Go      | opt-in `cookiejar`                   | caller supplies a list; without one "it is not secure" ([doc][g-jar])                       | no                           |
| .NET    | **on by default**                    | none in [`CookieContainer`][n-cookies]                                                      | no                           |
| reqwest | opt-in                               | `cookie_store` checks a list if the caller provides one; the [built-in jar][r-jar] does not | no                           |
| undici  | none; helpers to parse and serialize | none                                                                                        | [when serializing][u-cookie] |

Limits exist because `Set-Cookie` is an amplifier: the server writes once and the client repeats it on every request. curl accepts 50 per response, stores lines of up to 5,000 bytes and sends at most 150 cookies in 8,190 bytes ([limits][c-cookie-lim]), after an advisory in which a server's cookies made every later request fail ([CVE-2022-32205][cve-32205]). .NET allows 300 cookies, 20 per domain, of 4,096 bytes ([code][n-cookie-lim]).

Of curl's 258 advisories 19 concern cookies ([classification](./curl.md#advisory-classification)). Most are about domain equality: trailing dots, IP addresses treated as domains ([CVE-2014-3613][cve-3613]), suffix checks defeated by letter case ([CVE-2023-46218][cve-46218]).

### Position

Leave the jar out of the first release. If it comes, make it a separate module with three properties: a public suffix source is a constructor argument, with "host-only cookies" as the behaviour without one; the domain key is the canonical host produced by the URL parser; and all limits are fields with defaults. `Cookie` set by the caller counts as a credential for redirects.

---

## Proxies

### Standard

Plain `http` through a proxy uses the [absolute form][rfc9112-32] of the request target. Everything else uses [`CONNECT`](./concepts.md#upgrade-and-connect) and then behaves as if directly connected. [`Proxy-Authorization`][rfc9110-1172] applies only to the next proxy, so it belongs in the `CONNECT` request or in the absolute-form request, never inside the tunnel.

### Environment variables

`http_proxy`, `https_proxy`, `all_proxy` and `no_proxy` have no standard. The upper-case `HTTP_PROXY` collides with CGI, which turns a request header `Proxy:` into exactly that variable. The result is [httpoxy][httpoxy] (CVE-2016-5385 to 5388 and others): a remote client chose the server's outgoing proxy.

A guard takes one of two forms: never read the upper-case name, or ignore or refuse it when a CGI variable such as `REQUEST_METHOD` is set.

The exception list differs too:

| Client     | `NO_PROXY=foo.com` matches | `.foo.com` matches  | CIDR | Port | `*`        |
| ---------- | -------------------------- | ------------------- | ---- | ---- | ---------- |
| curl       | apex and subdomains        | the same            | yes  | no   | only alone |
| Go         | apex and subdomains        | subdomains only     | yes  | yes  | anywhere   |
| .NET       | **apex only**              | apex and subdomains | yes  | no   | no         |
| hyper-util | apex and subdomains        | the same            | yes  | no   | yes        |
| undici     | apex and subdomains        | the same            | no   | yes  | yes        |

Sources: [curl][c-noproxy], [Go][g-env-doc], [.NET][n-bypass], [hyper-util][hu-noproxy], [undici][u-env]. The same string means different things in every row. For an internal host the difference is whether its traffic, with credentials, goes to a third party. axios ignored CIDR entries ([CVE-2026-101899][ax-101899]) and missed IPv4-mapped IPv6 addresses ([CVE-2026-44492][ax-44492]).

A related trap is what to do with a value that does not parse. hyper-util's `build_lossy` ignores it and connects directly; `build_strict` was added to report it ([code][hu-lossy]).

### Leaks

- curl [CVE-2026-86414][cve-86414]: a proxy that answered `CONNECT` with 401 received the _origin's_ credentials.
- undici [CVE-2026-6734][u-6734]: a SOCKS5 agent used one pool for all origins, so requests went to the first origin whatever the target was.
- Go [CVE-2026-97053][go-97053]: an HTTP/2 connection to an `https` proxy was pooled under the target's authority.

The last two are pool-key errors: proxy, tunnel target and TLS parameters all belong in the [key](./curl.md#the-match-function).

### Position

Take the proxy as explicit configuration. Offer `proxyFromEnvironment()` as a separate function that reads lower-case names first, refuses upper-case `HTTP_PROXY` when `REQUEST_METHOD` or `GATEWAY_INTERFACE` is set, returns an error for a value that it cannot parse, and documents one `NO_PROXY` grammar: Go's, because it is the only one that is written down as a contract and expresses every case. Treat every response to `CONNECT` other than 2xx as an error of the tunnel, never as a response from the origin. Give the tunnel request its own header set with no path from the origin's credentials to it.

---

## Server-side request forgery

A service that fetches URLs given by its users can be pointed at its own network. Filtering the URL string does not help:

- **Names resolve to anything.** A public name may have an address such as 127.0.0.1.
- **Addresses have many spellings.** curl's security document calls filtering numerical addresses in URLs "a bad and error-prone idea because of the many different ways a numerical IPv4 address can be specified", and lists one to four fields in decimal, octal or hexadecimal ([doc][c-secdoc-ipv4]).
- **Resolution can change between check and use** (DNS rebinding). Resolving, checking and then letting the client resolve again is a race the attacker controls.
- **Redirects and proxies move the target** after the check. Through a proxy the client never sees the address at all.

The only reliable place is between resolution and `connect`, on the address that will actually be used:

| Client  | Hook at that place                                                                                            |
| ------- | ------------------------------------------------------------------------------------------------------------- |
| curl    | `CURLOPT_OPENSOCKETFUNCTION`, or [`CURLOPT_PREREQFUNCTION`][c-prereq], which also runs for reused connections |
| Go      | [`net.Dialer.Control`][g-control], called after the socket exists and before `connect`                        |
| .NET    | [`ConnectCallback`][n-connectcb], which replaces the whole connect step                                       |
| reqwest | a custom [`dns_resolver`][r-dns] that filters its answers (not called for literal addresses in a URL)         |
| undici  | the `lookup` option of its [DNS interceptor][u-dns] (not called for literal addresses)                        |

None of the five ships a deny list; a search of the reviewed sources for private and link-local ranges finds only Go's rule that loopback bypasses the proxy. Users are left to assemble one, and forget `169.254.0.0/16`, IPv4-mapped IPv6 or `64:ff9b::/96`. The [registry of special-purpose addresses][rfc6890] is the source for a complete one.

undici adds an example of the string problem: a `path` option that contained an absolute URL replaced the origin ([CVE-2022-35949][u-35949]).

### Position

Put an address filter in the connection layer as a parameter: `bool allow(in SocketAddress, in Origin)`. It runs on every candidate of the [happy eyeballs](./concepts.md#happy-eyeballs) list, on literal addresses, on the proxy address, and again when a pooled connection is reused, because the pool may have been filled under another policy; simplest is to make the filter's identity part of the pool key. Ship one implementation, `publicAddressesOnly`, tested against the special-purpose registry including mapped and translated forms. Combined with redirects off by default, this covers the usual attacks. Because the loop owns resolution and connection, there is no second resolution to race with.

---

## Content decoding

### Standard

`Content-Encoding` lists codings in the order applied. "deflate" means a zlib wrapper, with a note that some servers send raw DEFLATE ([RFC 9110 §8.4.1.2][rfc9110-deflate]). For zstd, [RFC 9659][rfc9659-3] says that decoders must support windows up to 8 MB and that encoders must not exceed it; [RFC 8878][rfc8878] by itself only _recommends_ that limit, so a decoder without an explicit setting may allocate far more.

### What clients do

| Client  | Default                            | Codings                 | Stacked codings           | Output limit                                                                 | zstd window               |
| ------- | ---------------------------------- | ----------------------- | ------------------------- | ---------------------------------------------------------------------------- | ------------------------- |
| curl    | off                                | gzip, deflate, br, zstd | [5][c-ce-max]             | none by default; [`CURLOPT_MAXFILESIZE`][c-maxfilesize] counts decoded bytes | [library default][c-zstd] |
| Go      | **on**, gzip only ([code][g-gzip]) | gzip                    | 1                         | none                                                                         | n/a                       |
| .NET    | [off][n-defaults]                  | gzip, deflate, br, zstd | [last one only][n-decomp] | none                                                                         | not examined              |
| reqwest | on per Cargo feature               | gzip, br, zstd, deflate | not examined              | none found                                                                   | not examined              |
| undici  | `fetch`: on                        | gzip, deflate, br, zstd | 5                         | [option, unlimited by default][u-decomp]                                     | [8 MiB][u-decomp]         |

"Deflate is ambiguous and not as popular as gzip" is Go's stated reason for leaving it out ([comment][g-gzip]). .NET and undici peek at the first bytes and guess; curl retries as raw DEFLATE when the zlib header is rejected.

### Bombs

Compression ratios have no useful upper bound from the client's point of view, and stacked codings multiply them. The recent record shows a consistent sequence, first the number of codings, then the size, then the paths around the limit:

1. Unbounded chain: curl [CVE-2022-32206][cve-32206], undici [CVE-2026-22036][u-22036], urllib3 [CVE-2025-66418][cve-66418].
2. Chain bounded, output not: undici [CVE-2026-84890][u-84890].
3. Output bounded for the caller, but one call expands everything internally: urllib3 [CVE-2025-66471][cve-66471].
4. Safeguard in place, but skipped when the body of a redirect response is drained: urllib3 [CVE-2026-21441][cve-21441].

### Position

Decoding is an adapter around the body stream, off by default; the client neither adds `Accept-Encoding` nor hides `Content-Length` unless it is installed. The adapter takes a mandatory output limit, writes into caller-owned buffers so that expansion is bounded per step, accepts exactly one coding, and rejects a zstd frame whose window exceeds 8 MiB before allocating. Support gzip (with `x-gzip`), br and zstd; do not advertise deflate, and return an error if it arrives. Bodies that are drained for connection reuse are never decoded.

---

## Caching

[RFC 9111][rfc9111] defines a cache precisely, and it is larger than it looks: freshness, `Vary`, validation, invalidation by unsafe methods, partial responses, and separate rules for shared caches. Two rules catch implementers. A shared cache must not reuse a response to a request with `Authorization` unless a directive permits it ([§3.5][rfc9111-35]). And `Set-Cookie` "does not inhibit caching" ([§7.3][rfc9111-73]), so a conforming shared cache will replay one user's cookie to another unless the server prevents it.

Of the five clients only undici ships a cache, an opt-in interceptor with a memory store of [1,024 entries and 100 MB][u-cache]. The other four leave it to the application or, for .NET and Go, to third parties.

The undici cache is a useful experiment. Of the 75 advisories the project had published by December 30, 2026, **17 concern the cache or its deduplication, all published between June 17 and December 4, 2026** (counted from the [advisory list][u-advisories] by summary and description). The subjects cover nearly every section of the RFC: whitespace in directives, `private` arguments, `Vary` added by a 304, mismatched `ETag`, unsafe methods, the `Host` header, `Set-Cookie`, redirects, and memory accounting. Most are cross-user disclosures.

**Position:** do not ship a cache. Provide a strict `Cache-Control` parser, `ETag` comparison and conditional request helpers, which an application-level cache needs, and leave storage and policy outside. If one is built later, it should be private by default, keyed on the full origin, and tested against a [conformance suite](./conformance-suites.md) before release.

---

## URL parsing

### Two standards

[RFC 3986][rfc3986] is a grammar. The [WHATWG URL Standard][whatwg-url] is an algorithm that also repairs input, and it states the aim to "obsolete the RFCs in the process". They disagree on valid-looking input:

| Input feature                      | RFC 3986                                             | WHATWG                            |
| ---------------------------------- | ---------------------------------------------------- | --------------------------------- |
| Backslash after an `http` scheme   | not allowed                                          | treated as `/`                    |
| Tab and newline inside             | not allowed                                          | removed                           |
| Number of slashes after the scheme | exactly two before an authority                      | any number for `http` and `https` |
| IPv4 host as `0x7f.1`              | a registered name; [§7.4][rfc3986-74] warns about it | parsed as 127.0.0.1               |
| Non-ASCII host                     | percent-encoded name                                 | IDNA processing (UTS 46)          |

curl takes the RFC as its base with documented exceptions (one to three slashes, spaces in `Location`, all IPv4 spellings) and expects parsers to differ: the moving specification makes it "unlikely that multiple parsers treat URLs the same way" ([doc][c-urlsyntax]).

The danger is not either standard but **two parsers in one request path**: the filter sees one host, the client connects to another. The advisories have that form: curl [CVE-2016-8624][cve-8624] ended the host at the wrong character, curl [CVE-2022-27780][cve-27780] accepted an encoded separator in the host. IDNA contributes its own: a label that decodes to pure ASCII is a second spelling of an ordinary name (Go [CVE-2026-39821][go-39821], Rust [`idna`][rustsec-idna]).

User information before the host is a phishing device. RFC 9110 tells recipients to treat it "as an error" in references from untrusted sources and forbids senders to generate it ([§4.2.4][rfc9110-424]).

### Library option

[ada][ada] is a WHATWG parser in C++ with IDNA included, no dependencies, a [C interface][ada-c], and an Apache 2.0 or MIT licence. Node.js users of undici already get WHATWG semantics through `URL`. ada allocates internally, so it does not fit an allocation-bounded path; it is a good differential oracle, and a possible backend for non-ASCII hosts.

### Position

Write a strict parser for `http` and `https` in D: RFC 3986 syntax without the repairs; host is a DNS name in ASCII, a dotted-decimal IPv4 address with four fields, or a bracketed IPv6 address; user information rejected; canonical lower-case host without a trailing dot; port as an integer with the default filled in. Any host whose last label is numeric but is not such an IPv4 address is an error, which removes the octal and hexadecimal ambiguity. Resolve `Location` with the RFC algorithm, then apply the same validation. The parsed `Origin` is the only thing later stages accept: pool key, HSTS, cookies, address filter and `Host` header all read the same fields. IDNA can wait; an ASCII `xn--` name passes through unchanged.

---

## HTTPS upgrade

**HSTS.** [RFC 6797][rfc6797-83] requires a conforming client to rewrite `http` to `https` for known hosts, mapping port 80 to 443 and keeping any other port. The header counts only over a secure transport, and never for an IP address ([§8.1][rfc6797-81]). Only curl implements it among the five, as an opt-in with at most [10,000][c-hsts-max] entries. Ten of its advisories concern this store: names that were not canonicalised before the lookup (trailing dot, IDN), a subdomain entry overwriting its parent's, and state lost between transfers.

**HTTPS records.** [RFC 9460 §9.5][rfc9460-95] asks clients to act as if redirected with 307 when an HTTPS record exists, and to place no more trust in it than in such a redirect over clear text. It is a performance and deployment feature, not a security control. curl reads ALPN and ECH from the record but not port, target name or address hints, and does not upgrade ([doc][c-httpsrr]). A search of the other four source trees finds no use of the record at all.

**Position:** a service that wants `https` should be able to say so directly. A client option `httpsOnly`, applied to the first request and to every redirect, gives a stronger guarantee than a learned list. Add an HSTS store later, only for browser-like uses. Use HTTPS records for ALPN when [resolution](./name-resolution.md) supports them.

---

## Observability

| Client  | What it exposes                                                                                                                                                                                |
| ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| curl    | Cumulative times from the start: queue, name lookup, connect, app connect (TLS), pre-transfer, post-transfer, start-transfer, total, redirect ([code][c-times])                                |
| Go      | [`httptrace.ClientTrace`][g-trace]: callbacks for connection wanted and obtained (with reuse and idle time), DNS, each connect, TLS, headers written, 100 and 1xx, request written, first byte |
| .NET    | Events per request phase and per connection ([code][n-telemetry]); metrics including `http.client.request.time_in_queue` ([code][n-metrics]); propagates trace context                         |
| undici  | [Diagnostics channels][u-diag] for request, client and proxy events                                                                                                                            |
| reqwest | No phase timings; `tower` layers around the connector and the client                                                                                                                           |

Common blind spots are time waiting in the pool, whether a connection was reused, and how many attempts a logical request took. [Coordinated omission](./concepts.md#coordinated-omission) starts with the first of these.

**Trace context.** [W3C Trace Context][trace-context] defines `traceparent` as four lower-case hexadecimal fields (version, 16-byte trace id, 8-byte parent id, flags), 55 characters in version 00. It is a header like any other; the client needs a place to add it _per attempt_, because each attempt has its own parent id.

**OpenTelemetry.** The [HTTP metrics conventions][otel-metrics] mark `http.client.request.duration` (a histogram in seconds) as stable. `http.client.open_connections`, `http.client.connection.duration` and `http.client.active_requests` are still in development. The [span conventions][otel-spans] want one client span per physical request, with `http.request.resend_count` for retries _and_ redirects, so retries hidden inside a client are a conformance gap.

**Position:** record monotonic timestamps in a fixed struct per attempt (queued, connection obtained, resolved, connected, TLS done, head sent, body sent, first byte, head complete, body complete) together with reuse, attempt number, protocol and negotiated TLS version. That costs a few clock reads and no allocation. Offer hooks as a compile-time parameter, so that the null hook costs nothing. Do not depend on an OpenTelemetry library; name the fields so that mapping is mechanical. Never put `Authorization`, `Cookie` or query strings into trace output by default.

---

## Lessons for `sparkles:http`

1. **Defaults decide.** Follow-redirects, use-cookies, read-environment and decode-gzip are each on in at least one major client, and each has advisories that affected people who did not know it was on. A new library can start with all four off.
2. **Types beat lists.** `Origin`, `Credential` bound to an origin, and a parsed URL remove the largest classes in this page: comparison errors and forgotten header names.
3. **Expose "was it processed?"** as part of every error.
4. **The address filter belongs in the connector**, and is easy here because one layer owns resolution, racing and connection.
5. **Every expansion needs a limit at the point of allocation**: cookies, decoded bytes, codings, redirects, retries.
6. **State from one hop or attempt must not be the input of the next.** Rebuild from the original request.
7. **Do not ship a cache or a cookie jar in the first version.** They are separate products with their own standards.

### Open questions

- Should the default for a stale connection on `PUT` and `DELETE` be to retry, as RFC 9110 permits, or not, as Go decided?
- Should the address filter be part of the pool key, or should a pool simply have one filter for its lifetime?
- Is refusing `deflate` acceptable for a client that never offered it, given that some servers send it anyway?
- Is a strict URL parser enough for `Location` values seen in practice, or are spaces and backslashes common enough to need curl's repairs? A corpus is needed; this page found no measurement.

## Sources

- Standards: [RFC 9110][rfc9110], [RFC 9111][rfc9111], [RFC 9113][rfc9113-87], [RFC 8470][rfc8470-52], [RFC 6265][rfc6265] and [draft 22][dt-6265bis] of its successor, [RFC 6797][rfc6797-83], [RFC 9460][rfc9460-95], [RFC 9659][rfc9659-3], [RFC 10008][rfc10008], [URL][whatwg-url] and [Fetch][fetch-redirect] standards, [Trace Context][trace-context]
- Source trees at the revisions named at the top, and the advisories linked in place
- [curl security considerations][c-secdoc], [URL syntax in curl][c-urlsyntax], [httpoxy][httpoxy]

<!-- References -->

[rfc9110]: https://www.rfc-editor.org/rfc/rfc9110
[rfc9110-154]: https://www.rfc-editor.org/rfc/rfc9110#section-15.4
[rfc9110-922]: https://www.rfc-editor.org/rfc/rfc9110#section-9.2.2
[rfc9110-421]: https://www.rfc-editor.org/rfc/rfc9110#section-15.5.20
[rfc9110-1023]: https://www.rfc-editor.org/rfc/rfc9110#section-10.2.3
[rfc9110-1172]: https://www.rfc-editor.org/rfc/rfc9110#section-11.7.2
[rfc9110-deflate]: https://www.rfc-editor.org/rfc/rfc9110#section-8.4.1.2
[rfc9110-424]: https://www.rfc-editor.org/rfc/rfc9110#section-4.2.4
[rfc9111]: https://www.rfc-editor.org/rfc/rfc9111
[rfc9111-35]: https://www.rfc-editor.org/rfc/rfc9111#section-3.5
[rfc9111-73]: https://www.rfc-editor.org/rfc/rfc9111#section-7.3
[rfc9112-32]: https://www.rfc-editor.org/rfc/rfc9112#section-3.2.2
[rfc9113-87]: https://www.rfc-editor.org/rfc/rfc9113#section-8.7
[rfc8470-52]: https://www.rfc-editor.org/rfc/rfc8470#section-5.2
[rfc6265]: https://www.rfc-editor.org/rfc/rfc6265
[dt-6265bis]: https://datatracker.ietf.org/doc/draft-ietf-httpbis-rfc6265bis/
[rfc6797-81]: https://www.rfc-editor.org/rfc/rfc6797#section-8.1
[rfc6797-83]: https://www.rfc-editor.org/rfc/rfc6797#section-8.3
[rfc6890]: https://www.rfc-editor.org/rfc/rfc6890
[rfc8878]: https://www.rfc-editor.org/rfc/rfc8878
[rfc9460-95]: https://www.rfc-editor.org/rfc/rfc9460#section-9.5
[rfc9659-3]: https://www.rfc-editor.org/rfc/rfc9659#section-3
[rfc10008]: https://www.rfc-editor.org/rfc/rfc10008
[rfc3986]: https://www.rfc-editor.org/rfc/rfc3986
[rfc3986-74]: https://www.rfc-editor.org/rfc/rfc3986#section-7.4
[whatwg-url]: https://url.spec.whatwg.org/
[fetch-redirect]: https://fetch.spec.whatwg.org/#http-redirect-fetch
[httpoxy]: https://httpoxy.org/
[trace-context]: https://www.w3.org/TR/trace-context-1/
[otel-metrics]: https://opentelemetry.io/docs/specs/semconv/http/http-metrics/
[otel-spans]: https://opentelemetry.io/docs/specs/semconv/http/http-spans/
[ada]: https://github.com/ada-url/ada/blob/565fd402d1d8978d1632cb85dc54bef28ea8e39d/README.md
[ada-c]: https://github.com/ada-url/ada/blob/565fd402d1d8978d1632cb85dc54bef28ea8e39d/include/ada_c.h
[th-redirect]: https://docs.rs/tower-http/0.7.1/src/tower_http/follow_redirect/mod.rs.html#322-342
[cve-27774]: https://curl.se/docs/CVE-2022-27774.html
[cve-32205]: https://curl.se/docs/CVE-2022-32205.html
[cve-32206]: https://curl.se/docs/CVE-2022-32206.html
[cve-3613]: https://curl.se/docs/CVE-2014-3613.html
[cve-46218]: https://curl.se/docs/CVE-2023-46218.html
[cve-86414]: https://curl.se/docs/CVE-2026-86414.html
[cve-8624]: https://curl.se/docs/CVE-2016-8624.html
[cve-27780]: https://curl.se/docs/CVE-2022-27780.html
[cve-requests-1]: https://github.com/advisories/GHSA-x84v-xcm2-53pg
[cve-urllib3-1]: https://github.com/advisories/GHSA-www2-v7xj-xrc6
[cve-66418]: https://github.com/advisories/GHSA-gm62-xv2j-4w53
[cve-66471]: https://github.com/advisories/GHSA-2xpw-w6gg-jr37
[cve-21441]: https://github.com/advisories/GHSA-38jv-5279-wg99
[cve-followr]: https://github.com/advisories/GHSA-cxjh-pqwp-8mfp
[ax-101899]: https://github.com/advisories/GHSA-44g4-m2mj-wpvx
[ax-44492]: https://github.com/advisories/GHSA-pjwm-pj3p-43mv
[go-45336]: https://pkg.go.dev/vuln/GO-2025-3420
[go-4673]: https://pkg.go.dev/vuln/GO-2025-3751
[go-97053]: https://pkg.go.dev/vuln/GO-2026-7049
[go-39821]: https://pkg.go.dev/vuln/GO-2026-5026
[rustsec-idna]: https://rustsec.org/advisories/RUSTSEC-2024-0421.html
[u-advisories]: https://github.com/nodejs/undici/security/advisories
[u-2023-45143]: https://github.com/nodejs/undici/security/advisories/GHSA-wqq4-5wpv-mx2g
[u-2024-24758]: https://github.com/nodejs/undici/security/advisories/GHSA-3787-6prv-h9w3
[u-120415]: https://github.com/nodejs/undici/security/advisories/GHSA-9v6h-8rgp-m69f
[u-141996]: https://github.com/nodejs/undici/security/advisories/GHSA-fgj4-8x8v-fqhm
[u-137987]: https://github.com/nodejs/undici/security/advisories/GHSA-w33r-f3gw-3gch
[u-16728]: https://github.com/nodejs/undici/security/advisories/GHSA-8xcm-r25x-g524
[u-18540]: https://github.com/nodejs/undici/security/advisories/GHSA-r53p-7pc4-xj5r
[u-6734]: https://github.com/nodejs/undici/security/advisories/GHSA-hm92-r4w5-c3mj
[u-35949]: https://github.com/nodejs/undici/security/advisories/GHSA-8qr4-xgw6-wmr3
[u-22036]: https://github.com/nodejs/undici/security/advisories/GHSA-g9mf-h72j-4rw9
[u-84890]: https://github.com/nodejs/undici/security/advisories/GHSA-3xpg-4rpp-hhhm
[psl]: https://github.com/publicsuffix/list/blob/fb7b2f6c14cfb03225337305b59adbc9a0fadc1e/public_suffix_list.dat
[c-redirs]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L364
[c-follow]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L1228-L1303
[c-allowed]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vauth/vauth.c#L136-L150
[c-retry]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/transfer.c#L582-L620
[c-retry-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/transfer.c#L634-L640
[c-tool-retry]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/src/tool_main.h#L30-L31
[c-ra]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/http.c#L3379-L3400
[c-psl]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cookie.c#L892-L965
[c-baddomain]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cookie.c#L339-L358
[c-prefix]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cookie.c#L1167-L1190
[c-cookie-lim]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cookie.h#L97-L121
[c-noproxy]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/proxy.c#L145-L288
[c-secdoc]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/libcurl-security.md
[c-secdoc-ipv4]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/libcurl-security.md#L205-L211
[c-prereq]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/opts/CURLOPT_PREREQFUNCTION.md
[c-ce-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/content_encoding.c#L56-L62
[c-zstd]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/content_encoding.c#L603-L672
[c-maxfilesize]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/libcurl/opts/CURLOPT_MAXFILESIZE.md
[c-urlsyntax]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/URL-SYNTAX.md#L16-L29
[c-hsts-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/hsts.h#L36
[c-httpsrr]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/HTTPSRR.md
[c-times]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/getinfo.c#L448-L522
[g-limit]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/client.go#L837-L842
[g-behav]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/client.go#L496-L534
[g-strip]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/client.go#L1009-L1054
[g-retry]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L827-L882
[g-replay]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/request.go#L1820-L1834
[g-backoff]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L735-L742
[g-jar]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/cookiejar/jar.go#L25-L61
[g-env-doc]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/vendor/golang.org/x/net/http/httpproxy/proxy.go#L28-L88
[g-control]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/dial.go#L206-L228
[g-gzip]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transport.go#L2438-L2465
[g-trace]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/httptrace/trace.go#L79-L161
[n-defaults]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/Common/src/System/Net/Http/HttpHandlerDefaults.cs#L13-L31
[n-redirect]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/RedirectHandler.cs#L30-L182
[n-canretry]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpConnection.cs#L649-L663
[n-retries]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.cs#L28
[n-421]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http3.cs#L108-L114
[n-cookies]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Primitives/src/System/Net/CookieContainer.cs#L664-L700
[n-cookie-lim]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Primitives/src/System/Net/CookieContainer.cs#L69-L71
[n-bypass]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/HttpEnvironmentProxy.cs
[n-connectcb]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/SocketsHttpHandler.cs#L439-L449
[n-decomp]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/DecompressionHandler.cs#L98-L124
[n-telemetry]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/HttpTelemetry.cs#L37-L190
[n-metrics]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Metrics/SocketsHttpHandlerMetrics.cs#L151-L165
[r-redirect]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/redirect.rs
[r-strip]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/redirect.rs#L239-L252
[r-budget]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/retry.rs#L14-L30
[r-budget-q]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/retry.rs#L114-L124
[r-jar]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/cookie.rs#L23-L31
[r-dns]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/async_impl/client.rs#L2412-L2426
[hu-retry]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/client.rs#L244-L279
[hu-noproxy]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/proxy/matcher.rs#L283-L300
[hu-lossy]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/proxy/matcher.rs#L305-L345
[u-redirect]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/handler/redirect-handler.js#L80-L180
[u-fetch]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/web/fetch/index.js#L1300-L1361
[u-retry]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/handler/retry-handler.js#L25-L160
[u-h2-replay]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/dispatcher/client-h2.js#L213-L226
[u-cookie]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/web/cookies/util.js#L280-L300
[u-env]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/docs/docs/api/EnvHttpProxyAgent.md
[u-dns]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/interceptor/dns.js#L143-L196
[u-decomp]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/interceptor/decompress.js#L74-L84
[u-cache]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/cache/memory-cache-store.js#L18-L20
[u-diag]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/core/diagnostics.js#L12-L31
