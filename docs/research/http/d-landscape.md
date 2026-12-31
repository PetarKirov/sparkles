# HTTP in D today

Sixteen D packages that speak HTTP, or part of it, compared by scope, I/O model, allocation and interface, with what is worth carrying into `sparkles:http`.

**Last reviewed:** December 30, 2026

| Package                           | Role                                       | Latest release               | I/O model                             | Reviewed revision                          |
| --------------------------------- | ------------------------------------------ | ---------------------------- | ------------------------------------- | ------------------------------------------ |
| [`std.net.curl`][curl-header]     | client (libcurl)                           | with Phobos                  | blocking easy handles                 | `c2f56bfaa2fdfe4f9a3242cb20778953348c879a` |
| [vibe-http][reg-vibe-http]        | client, server, experimental HTTP/2 server | 1.6.4 (December 17, 2026)    | fibers on vibe-core and eventcore     | `fad02b67da6b57a6238b21146e7d7d08fea44164` |
| [vibe-0][reg-vibe-0]              | client and server, HTTP/1.1 and 2          | 1.3.1 (August 19, 2026)      | fibers on libasync                    | `7d15ea2c8ee24b7e930d5946ef42165b2275604d` |
| [arsd-official][reg-arsd]         | client (`http2.d`), server (`cgi.d`)       | 12.1.3 (November 11, 2026)   | `select` loop; threads, processes     | `5fae927ad29a8e45262cb6868182adeba7ab26b0` |
| [requests][reg-requests]          | client                                     | 2.3.0 (November 25, 2026)    | blocking, optional vibe               | `33c265eb582ee534a010d4c6b874de30c9b2b34d` |
| [serverino][reg-serverino]        | server                                     | 0.8.9 (December 22, 2026)    | event-driven daemon, worker processes | `e4744b6e6decb1a0ac4318401e6e2c5f204d2041` |
| [ddhttpd][reg-ddhttpd]            | server                                     | 0.2.2 (December 28, 2026)    | own threads                           | `61ce85b94e04f453fd6890198d9b3203a8905703` |
| [photon-http][reg-photon-http]    | server                                     | 0.6.10 (November 6, 2025)    | blocking calls on photon fibers       | `a1172b184cef06f7ada0c87236c286f4ec3fc54c` |
| [handy-http-transport][reg-handy] | server                                     | 1.10.2 (August 26, 2026)     | blocking streams, task pool           | `9964809c4a56d6b5159297b63ee0ad692ac6bd7c` |
| [hunt-http][reg-hunt]             | client and server, HTTP/1.1 and 2          | 0.8.2 (March 3, 2022)        | hunt-net event loop                   | `9ca07e9bf9fa4806d73a0506c11fa16626e35c17` |
| [ae][reg-ae]                      | client and server                          | 0.0.4250 (December 26, 2026) | single-threaded callbacks             | `804d3a303334a0189310e15052592570e5026955` |
| [eve][reg-eve] (`httpd`, `httpc`) | client and server                          | 4.3.0 (December 6, 2026)     | event loop: epoll, io_uring, IOCP     | `c72f75135de636987e91bcd8ec5a22d32d34a197` |
| [httparsed][reg-httparsed]        | head parser                                | 1.2.2 (March 8, 2025)        | none                                  | `f2b0d18716bcf99da8466273b5dcfc7f8ec658c9` |
| [wire][reg-wire]                  | head and body parser (wraps `llhttp`)      | 1.0.4 (December 15, 2025)    | none                                  | `6c5965eb71dbe81a9abc74832bf7a8020835ae5b` |
| [libhttp2][reg-libhttp2]          | HTTP/2 session (nghttp2 translated)        | 1.0.1 (February 25, 2023)    | none                                  | `680ba79edd598bce11448da76cf1720a1117f5d1` |
| [botan][reg-botan]                | TLS and crypto (Botan translated)          | 3.13.2 (August 19, 2026)     | callbacks                             | `9acf1f5da1ea495d17b5de8fa64bb98a81b63117` |

Release dates come from the DUB registry's package API, queried on the review date. Line numbers refer to the reviewed revision, which can be newer than the release. The Phobos checkout dates from August 24, 2025.

---

## Overview

### What it solves

The table answers a practical question: can `sparkles:http` be avoided, or built from parts? Three findings decide it.

1. **No package offers an `@nogc nothrow` HTTP client or server.** The two `@nogc nothrow` pieces, httparsed and wire, are parsers. Everything with a connection in it throws, allocates from the GC, or both.
2. **Every complete stack owns its I/O.** Each has its own loop, thread pool or blocking socket. None exposes an engine a completion loop could drive.
3. **There are good rules to copy.** ddhttpd and serverino explain their framing rules in comments, quoted [below](#framing-rules-for-our-parser).

### Design philosophy

Four styles are visible, each traceable to what the author wanted to avoid.

- **Whole framework.** vibe-http, vibe-0, hunt-http and ae bring their own loop and stream types, and HTTP is one layer.
- **Minimal dependencies.** arsd ships files to copy. serverino advertises no dependencies. ddhttpd states its reason first: "vibe-http is too heavy (compile-time)" ([README][ddhttpd-readme]). Compile time was reason enough to write a new package.
- **Translation.** libhttp2, botan and hunt-http carry nghttp2, Botan and Jetty into D. They inherit mature state machines, and also the duty to follow upstream's security fixes.
- **Parser only.** httparsed says it "doesn't allocate anything on it's own (`nothrow @nogc`)" ([README][httparsed-readme]) and leaves everything else to the caller.

---

## How it works

### Architecture & I/O boundary

Nothing in D separates protocol from I/O as a public interface. ddhttpd comes closest: its HTTP module is documented as "HTTP/1.1 request parsing and response formatting, free of any I/O" ([`http.d`][ddhttpd-module]), but the whole module is `package`-visible. Its functions have the shape the rest of this survey recommends:

```d
size_t findHeadEnd(const(ubyte)[] buf, size_t from);
int parseRequestHead(const(char)[] block, ref HeaderField[] storage, out RequestHead head);
// ChunkedDecoder
Result feed(const(ubyte)[] input, ref ubyte[] output, out size_t consumed);
```

`from` resumes the search for the blank line, the header slots belong to the caller, and `feed` reports how much it consumed, so an incomplete line stays in the caller's buffer.

photon goes the opposite way. It replaces libc's system-call wrappers so that blocking code yields to a fiber scheduler: "LibC syscall wrapper is overriden to be aware of D fiber scheduling and transparently uses the same eventloop if called on a fiber" ([README][photon-readme]). Any blocking library then works, `std.net.curl` included, at the price of interposing on the C library for the whole process.

serverino isolates failure by process. A daemon parses requests and passes them to workers, which are terminated after `maxRequestTime`, five seconds by default ([`config.d`][serverino-config]). Few HTTP servers can bound a handler that never yields; this one can, because it kills a process rather than cancelling a fiber.

### HTTP/1.1 parsing & framing

#### Framing rules for our parser

The rules are short. A server "MUST reject, with a response status code of 400 (Bad Request), any received request message that contains whitespace between a header field name and colon" ([RFC 9112 §5.1][rfc9112-ws]). A `Transfer-Encoding` whose last coding is not chunked, or a length that is not a single valid number, leaves the length undeterminable, and the server must answer 400 and close ([RFC 9112 §6.3][rfc9112-invalid]). Why this matters is described under [request smuggling](./concepts.md#request-smuggling), and the position per input is in [HTTP/1.1 parsing](./http1-parsing.md).

serverino shows how to leave a feature out. It does not decode chunked bodies, but it detects the header and answers 501, with the reason in a comment: "reject it instead of parsing the body as the next pipelined request (request smuggling)" ([`communicator.d`][serverino-te]).

#### A short header loop

Quoted from ddhttpd's [`http.d`][ddhttpd-head]:

```d
size_t colon;
while (colon < line.length && isTokenChar(line[colon]))
    ++colon;
// Also refuses whitespace before the colon, a smuggling vector
if (colon == 0 || colon >= line.length || line[colon] != ':')
    return 400;
```

Scanning for the first byte that is _not_ a token character and demanding a colon there rejects spaces, controls and empty names in one test. Its chunk decoder caps the size line at 1,024 bytes and trailers at 8,192, checks overflow with `size >> 59` before each shift, and requires that a digit was seen ([`http.d`][ddhttpd-chunk]). serverino parses `Content-Length` digit by digit with an explicit overflow test, and requires repeated values to agree ([`communicator.d`][serverino-cl]).

### HTTP/2

| Package              | State                                                                                                                                |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| vibe-http            | server only, off by default: "Enable _experimental_ HTTP/2 support" ([`server.d`][vibe-h2opt])                                       |
| vibe-0               | client and server over libhttp2, selected through ALPN ([`client.d`][vibe0-h2])                                                      |
| hunt-http            | client and server, "tested" in its feature table ([README][hunt-readme]); last commit March 3, 2022                                  |
| `std.net.curl`       | whatever libcurl was built with; the status-line parser accepts the `HTTP/2 200` line that libcurl synthesises ([`curl.d`][curl-h2]) |
| arsd                 | none. "http2.d, despite its name, does NOT implement HTTP/2.0" ([`http2.d`][arsd-name])                                              |
| handy-http-transport | an empty placeholder module                                                                                                          |
| the others           | none found                                                                                                                           |

vibe-http's own documentation calls its HTTP/2 support experimental, and the part that delivers `DATA` to the handler is still marked `TODO` ([`server.d`][vibe-h2data]).

Abuse patterns and counters are described in [concepts](./concepts.md#http2-frames-and-streams) and [HPACK](./hpack.md).

libhttp2 is the more complete engine. It is a full translation of nghttp2's session, runs "exclusively on manual memory allocations" and is tested with nghttp2's own unit tests ([README][libhttp2-readme]). The last commit is from March 2, 2023.

### TLS & ALPN

Finding the system's trust store is a requirement of its own, which [the TLS page](./tls.md#trust-stores) treats.

Botan is the only TLS implementation in D source that a stack here uses. Its README describes TLS 1.2 as the default offer and 1.3 as opt-in, with a default policy that "still rejects 1.3" ([README][botan-readme]). It also warns that a full test build "can exhaust LDC on large suites". Everything else binds a C library. The registry also lists a `rustls` binding (last release December 21, 2022) and `ddn-net-tls`, described as pure D (October 2, 2026); we read neither.

### Connection lifecycle

- **Retry.** requests resends once when a reused connection dies without a response, and only if `isIdempotent(_method)` ([`http.d`][requests-retry]). See [replay and retry](./concepts.md#replay-and-retry).
- **Keep-alive margin.** vibe-http reads the server's `Keep-Alive: timeout=N` and stops reusing the connection at that moment ([`client.d`][vibe-ka]), without the safety margin that [undici found necessary](./javascript.md#the-margin-is-not-enough).
- **Unread bodies.** vibe-http reads the rest of an unconsumed request body, up to `maxRequestSize`, before it reuses the connection ([`server.d`][vibe-drain]). handy-http-transport closes after every request ([`transport.d`][handy-close]).
- **Deadlines.** vibe-http's `maxRequestTime` defaults to zero, meaning no limit, and is documented as "not supported yet" ([`server.d`][vibe-limits]), although the HTTP/1 path does wrap the reader when it is set. ae has a single idle timer, 30 seconds by default.

ddhttpd has the best timeout design in the group, and it fits in one `switch` ([`daemon.d`][ddhttpd-timeout]):

```d
case Phase.head:
    // From a fixed point, a trickle of bytes must not extend it
    late = config.timeout > Duration.zero && now - began >= config.timeout;
    break;
case Phase.body_:
    late = config.timeout > Duration.zero && (now - lastActive >= config.timeout ||
        now - began >= config.timeout + (received / MIN_BODY_RATE).seconds);
    break;
```

The head has a deadline from a fixed start. The body has an idle limit _and_ a deadline that grows by one second for every 500 bytes received, which is a throughput floor in one expression. A peer that sends one byte per idle interval is caught in both phases. The write phase has only the idle limit.

### Memory, buffers & backpressure

Allocation from the GC is normal in every complete stack: header strings are duplicated, bodies are appended to arrays. Counting the word `@nogc` says little. The vibe-http tree contains it 51 times, mostly in HPACK and frame helpers, while the request path allocates and throws.

Two buffer designs deserve attention.

**photon-http stores offsets, not slices.** A `Slice` is a pair of indices into the connection buffer. `compact()` moves the data and subtracts the shift from each stored pair ([`photon-http`][photon-compact]). This is the one arrangement in which a growing or compacting buffer cannot leave a header dangling, and it suits completion I/O, where the buffer returns from the kernel by value.

**httparsed keeps no state.** The caller passes the whole buffer and `ref uint lastPos`; a partial message returns `-ParserError.partial` ([`httparsed.d`][httparsed-api]). Parts are delivered to whichever callbacks the message type declares, found by introspection:

```d
static if (__traits(hasMember, m_msg, "onHeader"))
```

A callback may return nothing, or an integer that stops the parse. Declining `onHeader` removes the call at compile time. It is Design by Introspection applied to a parser, and it fits [the repository's own guideline](../../guidelines/design-by-introspection-00-intro.md). Two of its choices would have to change: it accepts a bare LF as a line ending, and it reports a folded line as a header whose name is `null` ([`httparsed.d`][httparsed-lines]).

wire takes the third route and wraps `llhttp` 9.3 behind an `@nogc nothrow` interface with 64 header slots, storing views into the caller's buffer ([README][wire-readme]). It inherits a widely tested state machine, together with [llhttp's lenient flags and its callback shape](./javascript.md#llhttp-a-generated-state-machine).

### Limits & hardening

| Limit           | vibe-http ([src][vibe-limits]) | serverino ([src][serverino-config])     | ddhttpd ([src][ddhttpd-module])                           | arsd `cgi.d`                       | requests ([src][requests-limits]) |
| --------------- | ------------------------------ | --------------------------------------- | --------------------------------------------------------- | ---------------------------------- | --------------------------------- |
| header block    | 8,192 bytes                    | 16 KiB, then 431 ([src][serverino-431]) | 8,192 bytes ([src][ddhttpd-config]); 100 fields, then 431 | not checked                        | 32 KiB                            |
| header line     | 4,096 bytes                    | —                                       | —                                                         | —                                  | —                                 |
| body            | 2,097,152 bytes                | 10 MiB, then 413                        | 8 MiB ([src][ddhttpd-config])                             | 5,000,000 bytes ([src][cgi-limit]) | unlimited                         |
| trailers        | refused                        | not supported                           | 8,192 bytes                                               | not checked                        | —                                 |
| keep-alive idle | 10 s                           | 3 s                                     | 30 s                                                      | not checked                        | —                                 |
| whole request   | none by default                | 5 s in the worker                       | 30 s head; body at least 500 B/s ([src][ddhttpd-timeout]) | not checked                        | 30 s per connect and read         |

One advisory is published. [GHSA-hm69-r6ch-92wx][vibe-ghsa] (October 15, 2025, no CVE number) records that vibe-http gave `Content-Length` priority when both framings were present. Versions before 1.3.2 are affected and 1.3.3 is listed as patched. The fix refuses the combination, and the code names the advisory.

---

## Performance techniques

D packages publish few figures, and none that this review could reproduce. What is visible in code:

- **Vector scanning.** httparsed uses SSE4.2 range comparison under LDC when the target supports it, following picohttpparser.
- **Per-connection reuse.** vibe-http uses thread-local free lists and per-request region allocators. wire keeps one idle parser per thread.
- **Fewer passes.** photon-http, ddhttpd and httparsed resume the search for the blank line where the last read ended. Starting over after every read is quadratic for a head that arrives in small pieces.

wire's README lists "2,023 MB/s" for a 2.1 KB request timed at "1 μs" ([README][wire-readme]). A figure with one significant digit of time does not support four digits of throughput, so it says only that parsing is about a microsecond. Our own measurements of candidate techniques are in [HTTP/1.1 parsing](./http1-parsing.md#measured).

---

## Types worth learning from

### Header maps

| Type                    | Shape                                                                                           | Keeps order, duplicates | Allocation                |
| ----------------------- | ----------------------------------------------------------------------------------------------- | ----------------------- | ------------------------- |
| vibe `InetHeaderMap`    | `DictionaryList!(string, false, 12)`: 12 fields inline, then a GC array; linear search, no case | both                    | none up to 12 fields      |
| ae `Headers`            | `Header[][CIAsciiString]`: hash map of lists, original name kept per value ([src][ae-headers])  | duplicates              | per name                  |
| ddhttpd `HeaderField[]` | caller-supplied slots, name and value slices into the head                                      | both                    | grows the slot array only |
| handy-http              | `string[][string]`                                                                              | duplicates              | per name                  |
| requests                | `string[string]`, names lowered                                                                 | neither                 | per name                  |

[`InetHeaderMap`][vibe-headermap] is the best general-purpose design here. Most messages have few headers, so linear search over an inline array wins, order and duplicates survive for `Set-Cookie`, and the case the sender used is preserved. `getAll` has a callback form that does not allocate. `DictionaryList` also offers an optional per-field key checksum that rejects most mismatches without comparing strings.

### URL types

Two designs to borrow: vibe's `InetPath` separates encoded from decoded segments in the type, and arsd's `Uri` splits all components by the RFC's own regular expression written out as loops. The rules for ours are in [client policy](./client-policy.md).

---

## The gap

| Need of `sparkles:http`              | Closest existing piece           | What is missing                                                                |
| ------------------------------------ | -------------------------------- | ------------------------------------------------------------------------------ |
| `@nogc nothrow` HTTP/1.1 head parser | httparsed; ddhttpd for the rules | httparsed has no strict mode; ddhttpd's module is internal and grows GC arrays |
| body framing as values               | ddhttpd `ChunkedDecoder`         | `@nogc`, output that borrows instead of appending                              |
| HTTP/2 engine with abuse limits      | libhttp2                         | an interface for a completion loop                                             |
| HPACK                                | libhttp2, vibe-http              | `@nogc` over caller-owned memory                                               |
| TLS over caller-owned buffers        | botan; OpenSSL bindings          | completion-friendly interface, TLS 1.3 by default                              |
| pooled client on a completion loop   | none                             | everything                                                                     |
| errors as values                     | handy-http (`Either`)            | the pattern stops at the transport; handlers throw                             |
| deterministic tests                  | none found                       | simulated network and clock                                                    |

The conclusion is that D has the parts to learn from and none to depend on. The rules can come from ddhttpd and serverino, the shape from httparsed and photon's offsets, the timeouts from ddhttpd, the header map from vibe-container. The baseline that `sparkles:http` itself already provides is described in [Sparkles baseline](./sparkles-baseline.md).

---

## Lessons for `sparkles:http`

1. **Make the framing decision one total function** that returns a value or an error.
2. **Write one digits-only decimal reader and one hexadecimal reader,** as [RFC 9112 §6.3][rfc9112-invalid] needs them, both returning `Expected`.
3. **Scan for the first non-token byte, then demand the colon,** as ddhttpd does. It is one loop.
4. **Collect the framing fields during the parse into typed fields.**
5. **Give the head a fixed deadline and the body a throughput floor,** as ddhttpd does, and add the same floor to writes.
6. **Store headers as offsets,** as photon-http does. Then buffers can move through owned completions and compaction, and no slice outlives a move.
7. **Verify TLS by default,** and fail to connect when no trust store is found.
8. **Parse a URL once.** The client should accept only a parsed type, whose host, port and path are what goes to the resolver, the `Host` header and SNI.
9. **Take ddhttpd's motivation seriously.** A package split into a small engine and optional layers, with cheap imports, answers the complaint that produced several of these projects.

---

## Strengths

- Active maintenance: ten of the sixteen packages had a release in or after August 2026.
- Several HTTP/1.1 request parsers in plain D, some short enough to read in a sitting.
- A slow-peer defence in ddhttpd that covers head and body separately.
- An `@nogc nothrow @safe` head parser that adapts to its caller by introspection.
- Workable designs for headers (`DictionaryList`) and movable buffers (photon's offsets).
- `std.net.curl` gives any program HTTP/2 and TLS today, wherever libcurl can be installed.

## Weaknesses

- No `@nogc nothrow` client or server, and no public engine without I/O.
- HTTP/2 is experimental, dormant, or a translation.
- There is no shared conformance test suite.

## Key design decisions and trade-offs

| Decision                               | Taken by               | Gain                                     | Cost                                                                 |
| -------------------------------------- | ---------------------- | ---------------------------------------- | -------------------------------------------------------------------- |
| Fibers and blocking streams throughout | vibe-http, photon-http | sequential code for handler and protocol | the engine cannot run without the loop                               |
| Interpose on libc                      | photon                 | any blocking library becomes concurrent  | process-wide effect; the platform's system-call list must be tracked |
| Worker processes                       | serverino              | a stuck or crashing handler is contained | no shared memory; a copy between daemon and worker                   |
| Translate a C or C++ library           | libhttp2, botan        | a complete, tested state machine         | upstream security fixes must be ported by hand                       |
| Wrap a C parser                        | wire                   | llhttp's coverage at once                | C toolchain in the build, callback shape                             |
| Refuse chunked requests with 501       | serverino              | no chunk decoder to get wrong            | clients that stream uploads fail                                     |
| Exceptions for protocol errors         | most                   | short code                               | GC allocation under attack                                           |
| Inline header slots, then the heap     | vibe-container         | no allocation for ordinary messages      | two code paths                                                       |

---

## Not verified

- eve was read from the copy DUB fetched for the pinned revision, because its host did not answer on the review date.
- `ddn-net-tls`, `rustls`, `lighttp`, `collie` and `archttp` were seen in the registry only. The last releases of `lighttp` and `collie` date from 2020 and 2018.
- Cells marked "not checked" were not read. "Not found" means a search of the source found nothing, not proof of absence.

## Sources

Source code at the revisions in the first table; the DUB registry; RFC 3986, RFC 7541 and RFC 9112.

<!-- References -->

[reg-vibe-http]: https://code.dlang.org/packages/vibe-http
[reg-vibe-0]: https://code.dlang.org/packages/vibe-0
[reg-arsd]: https://code.dlang.org/packages/arsd-official
[reg-requests]: https://code.dlang.org/packages/requests
[reg-serverino]: https://code.dlang.org/packages/serverino
[reg-ddhttpd]: https://code.dlang.org/packages/ddhttpd
[reg-photon-http]: https://code.dlang.org/packages/photon-http
[reg-handy]: https://code.dlang.org/packages/handy-http-transport
[reg-hunt]: https://code.dlang.org/packages/hunt-http
[reg-ae]: https://code.dlang.org/packages/ae
[reg-eve]: https://code.dlang.org/packages/eve
[reg-httparsed]: https://code.dlang.org/packages/httparsed
[reg-wire]: https://code.dlang.org/packages/wire
[reg-libhttp2]: https://code.dlang.org/packages/libhttp2
[reg-botan]: https://code.dlang.org/packages/botan
[curl-header]: https://github.com/dlang/phobos/blob/c2f56bfaa2fdfe4f9a3242cb20778953348c879a/std/net/curl.d#L3-L6
[curl-h2]: https://github.com/dlang/phobos/blob/c2f56bfaa2fdfe4f9a3242cb20778953348c879a/std/net/curl.d#L2513-L2515
[vibe-drain]: https://github.com/vibe-d/vibe-http/blob/fad02b67da6b57a6238b21146e7d7d08fea44164/source/vibe/http/internal/http1/server.d#L338-L343
[vibe-limits]: https://github.com/vibe-d/vibe-http/blob/fad02b67da6b57a6238b21146e7d7d08fea44164/source/vibe/http/server.d#L656-L678
[vibe-h2opt]: https://github.com/vibe-d/vibe-http/blob/fad02b67da6b57a6238b21146e7d7d08fea44164/source/vibe/http/server.d#L597-L598
[vibe-ka]: https://github.com/vibe-d/vibe-http/blob/fad02b67da6b57a6238b21146e7d7d08fea44164/source/vibe/http/client.d#L1210-L1232
[vibe-h2data]: https://github.com/vibe-d/vibe-http/blob/fad02b67da6b57a6238b21146e7d7d08fea44164/source/vibe/http/internal/http2/server.d#L430-L451
[vibe-headermap]: https://github.com/vibe-d/vibe-inet/blob/a25365d4e327ea36027fdd2569ebcadb0d986a45/source/vibe/inet/message.d#L364-L375
[vibe-ghsa]: https://github.com/vibe-d/vibe.d/security/advisories/GHSA-hm69-r6ch-92wx
[vibe0-h2]: https://github.com/etcimon/vibe.0/blob/7d15ea2c8ee24b7e930d5946ef42165b2275604d/source/vibe/http/client.d#L464-L474
[arsd-name]: https://github.com/adamdruppe/arsd/blob/5fae927ad29a8e45262cb6868182adeba7ab26b0/http2.d#L23-L25
[cgi-limit]: https://github.com/adamdruppe/arsd/blob/5fae927ad29a8e45262cb6868182adeba7ab26b0/cgi.d#L689
[requests-retry]: https://github.com/ikod/dlang-requests/blob/33c265eb582ee534a010d4c6b874de30c9b2b34d/source/requests/http.d#L1562-L1568
[requests-limits]: https://github.com/ikod/dlang-requests/blob/33c265eb582ee534a010d4c6b874de30c9b2b34d/source/requests/http.d#L149-L156
[serverino-config]: https://github.com/trikko/serverino/blob/e4744b6e6decb1a0ac4318401e6e2c5f204d2041/source/serverino/config.d#L323-L385
[serverino-cl]: https://github.com/trikko/serverino/blob/e4744b6e6decb1a0ac4318401e6e2c5f204d2041/source/serverino/communicator.d#L1201-L1236
[serverino-te]: https://github.com/trikko/serverino/blob/e4744b6e6decb1a0ac4318401e6e2c5f204d2041/source/serverino/communicator.d#L1273-L1281
[serverino-431]: https://github.com/trikko/serverino/blob/e4744b6e6decb1a0ac4318401e6e2c5f204d2041/source/serverino/communicator.d#L1326-L1332
[ddhttpd-readme]: https://github.com/dd86k/ddhttpd/blob/61ce85b94e04f453fd6890198d9b3203a8905703/README.md
[ddhttpd-module]: https://github.com/dd86k/ddhttpd/blob/61ce85b94e04f453fd6890198d9b3203a8905703/source/ddhttpd/http.d#L1-L11
[ddhttpd-head]: https://github.com/dd86k/ddhttpd/blob/61ce85b94e04f453fd6890198d9b3203a8905703/source/ddhttpd/http.d#L68-L165
[ddhttpd-config]: https://github.com/dd86k/ddhttpd/blob/61ce85b94e04f453fd6890198d9b3203a8905703/source/ddhttpd/daemon.d#L51-L66
[ddhttpd-timeout]: https://github.com/dd86k/ddhttpd/blob/61ce85b94e04f453fd6890198d9b3203a8905703/source/ddhttpd/daemon.d#L1091-L1113
[ddhttpd-chunk]: https://github.com/dd86k/ddhttpd/blob/61ce85b94e04f453fd6890198d9b3203a8905703/source/ddhttpd/http.d#L243-L343
[photon-readme]: https://github.com/DmitryOlshansky/photon/blob/f5dc57d85a8e94a2230023a7eb32db037ddbc3be/README.md
[photon-compact]: https://github.com/DmitryOlshansky/photon-http/tree/a1172b184cef06f7ada0c87236c286f4ec3fc54c
[handy-close]: https://github.com/handy-http/handy-http-transport/blob/9964809c4a56d6b5159297b63ee0ad692ac6bd7c/source/handy_http_transport/http1/transport.d#L168-L170
[hunt-readme]: https://github.com/huntlabs/hunt-http/blob/9ca07e9bf9fa4806d73a0506c11fa16626e35c17/README.md#L7-L11
[ae-headers]: https://github.com/CyberShadow/ae/blob/804d3a303334a0189310e15052592570e5026955/net/ietf/headers.d#L25-L71
[httparsed-readme]: https://github.com/tchaloupka/httparsed/blob/f2b0d18716bcf99da8466273b5dcfc7f8ec658c9/README.md#L13-L21
[httparsed-api]: https://github.com/tchaloupka/httparsed/blob/f2b0d18716bcf99da8466273b5dcfc7f8ec658c9/source/httparsed.d#L41-L58
[httparsed-lines]: https://github.com/tchaloupka/httparsed/blob/f2b0d18716bcf99da8466273b5dcfc7f8ec658c9/source/httparsed.d#L160-L216
[wire-readme]: https://github.com/federikowsky/Wire/blob/6c5965eb71dbe81a9abc74832bf7a8020835ae5b/README.md#L107-L122
[libhttp2-readme]: https://github.com/etcimon/libhttp2/blob/680ba79edd598bce11448da76cf1720a1117f5d1/README.md
[botan-readme]: https://github.com/etcimon/botan/blob/9acf1f5da1ea495d17b5de8fa64bb98a81b63117/README.md#L27-L57
[rfc9112-ws]: https://www.rfc-editor.org/rfc/rfc9112#section-5.1
[rfc9112-invalid]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
