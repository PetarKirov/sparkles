# Conformance Suites

Which test suites can hold an HTTP client and server to account, what each one really checks, how to run it here, and what remains for us to write.

| Field              | Value                                                                                                                                                                                       |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Question           | Which suites exist, in which direction do they push, and can they run in a D test or a CI job                                                                                               |
| Suites reviewed    | 24, from local clones; the counts were derived from the files, not from the suites' own documentation                                                                                       |
| Suites run         | [h2spec][h2spec] and its client counterpart `h2specd`, [Http11Probe][h11p]                                                                                                                  |
| Targets of the run | nginx 1.28.3, nghttpd and nghttp 1.70.0, H2O 2.3.0-rolling-2025-11-08, HAProxy 3.2.9, curl 8.22.0, and `sparkles:http` at `64eedfcde`                                                       |
| Experiment         | [`baseline-probe.d`](./baseline-probe.d)                                                                                                                                                    |
| Companion pages    | [Security](./security.md), [HTTP/1.1 parsing](./http1-parsing.md), [HPACK](./hpack.md), [TLS](./tls.md), [benchmarks](./benchmarks.md), [the current Sparkles code](./sparkles-baseline.md) |

**Last reviewed:** December 30, 2026

---

## What the evidence says, in short

- **There is no official suite.** The HTTP Working Group's position is that the specification is the authority; a 2024 proposal for a shared suite quotes its wiki that there is "no official conformance test suite" ([list archive][ietf-suite]).
- **Servers are well covered; clients are not.** The largest set of hostile _responses_ is a directory of 102 files in the browsers' [Web Platform Tests](#vectors-worth-vendoring). Nobody publishes a hostile HTTP/1.1 server that a client library can be pointed at.
- **h2spec does test clients.** Its repository has a second program, `h2specd`, with 57 cases, which the README does not mention. It reports three failures for curl 8.22.0.
- **h2spec tests RFC 7540, not RFC 9113.** Some of its verdicts are wrong today, and an implementation that chases a clean run would have to give up correct behaviour. The [list](#h2spec-verdicts-that-are-wrong-under-rfc-9113) is below.
- **Two of the three tools exit 0 on failure.** `h2specd` and Http11Probe need their output parsed; used as a plain CI step they always pass.
- **The present Sparkles parser fails most of it.** 40 of the 48 heads in `baseline-probe.d` are decided differently from what the RFC asks, 28 of them against a MUST.

---

## Catalogue

"Direction" says who is under test. _Drives a server_: the suite is the client. _Serves a client_: the suite is the server. _Vectors_: data files that need no process.

### Protocol suites

| Suite                                    | Tests                               | Direction                           | Cases                                                          | Format              | Licence           | Needs                           | Last commit |
| ---------------------------------------- | ----------------------------------- | ----------------------------------- | -------------------------------------------------------------- | ------------------- | ----------------- | ------------------------------- | ----------- |
| [h2spec][h2spec]                         | HTTP/2 and HPACK server             | drives a server                     | 147 (95 HTTP/2, 44 generic, 8 HPACK); one only with `-S`       | Go code             | MIT               | Go to build                     | 2022-06-25  |
| [h2specd][h2specd-main], same repository | HTTP/2 client                       | serves a client                     | 57                                                             | Go code             | MIT               | Go to build                     | 2022-06-25  |
| [httpwg][httpwg] crate, from loona       | HTTP/2 server, against RFC 9113     | drives a server                     | 107 public test functions                                      | Rust code           | MIT or Apache-2.0 | Rust                            | 2024-12-03  |
| [Http11Probe][h11p]                      | HTTP/1.1 server                     | drives a server                     | 261; 206 scored                                                | C# code, JSON out   | MIT               | .NET 10 SDK                     | 2026-12-29  |
| [HTTP Garden][garden]                    | HTTP/1.1 servers and proxies        | drives many servers and compares    | none; 36 servers and 14 proxies as references                  | Python, REPL        | GPL-3.0           | Docker, Python 3.12             | 2026-05-27  |
| [smuggler][smuggler]                     | Smuggling through a proxy           | drives a server                     | 14 default, 36 exhaustive header mutations                     | Python              | MIT               | Python                          | 2021-04-28  |
| [HTTP Request Smuggler][hrs]             | Smuggling, all PortSwigger research | drives a deployment                 | not derived                                                    | Java, Burp add-on   | Apache-2.0        | Burp Suite                      | 2026-08-13  |
| [curl's test-suite][curl-tests]          | curl                                | serves a client                     | 2,309 files; 391 more in [`tests/http`][curl-pytest]           | XML, pytest         | curl licence      | Perl, Python, a curl binary     | 2026-12-30  |
| [Dart client conformance][dart]          | HTTP client API                     | serves a client                     | 118 test calls                                                 | Dart code           | BSD-3-Clause      | Dart; tied to its `Client`      | 2026-12-17  |
| [VTest2][vtest]                          | Any server, client or proxy         | both ends scripted                  | a language, not a suite; 476 scripts in [HAProxy][ha-regtests] | `.vtc` scripts      | BSD-2-Clause      | C                               | 2026-02-18  |
| [cache-tests][cache]                     | Caches                              | drives a cache, with its own origin | 480 in 26 groups (180 required, 153 optimal, 147 behaviour)    | JavaScript          | BSD-3-Clause      | Node 22.19                      | 2026-12-29  |
| [REDbot][redbot], [httplint][httplint]   | One resource: caching, negotiation  | drives a server                     | about 60 test files in httplint                                | Python              | MIT style         | Python                          | 2026-10-28  |
| [Web Platform Tests][wpt]                | Browsers                            | serves a client                     | cookies 90, fetch 552, URL 35 tests                            | HTML, JavaScript    | BSD-3-Clause      | a browser and `wpt serve`       | 2026-11-28  |
| [BoGo][bogo] (BoringSSL)                 | A TLS library, both roles           | scripted peer                       | 1,023 static registrations; more are generated                 | Go code, JSON       | BoringSSL licence | Go, a [shim program][bogo-port] | 2026-12-25  |
| [tlsfuzzer][tlsfuzzer]                   | A TLS server                        | drives a server                     | 168 scripts                                                    | Python              | GPL-2.0           | Python                          | 2026-11-18  |
| [testssl.sh][testssl]                    | A deployed TLS server               | drives a server                     | not derived                                                    | shell               | GPL-2.0           | bash, OpenSSL                   | 2026-12-28  |
| [badssl.com][badssl]                     | A TLS client's verdicts             | serves a client                     | one virtual host per fault                                     | nginx configuration | Apache-2.0        | Docker, or the public site      | 2026-06-01  |

Only `testssl.sh` is in nixpkgs, together with `varnish`, whose `varnishtest` is the ancestor of VTest. h2spec, tlsfuzzer, VTest and Wycheproof are not. The others need a package of ours; h2spec needs five Go modules and nothing else.

### Vectors worth vendoring

These run inside a `unittest`, without a process, a network or a foreign runtime.

| Source                                    | Content                                                                                      | Count                                                              | Licence      | Use in Sparkles                                                                                       |
| ----------------------------------------- | -------------------------------------------------------------------------------------------- | ------------------------------------------------------------------ | ------------ | ----------------------------------------------------------------------------------------------------- |
| [llhttp `test/`][llhttp-tests]            | HTTP/1.1 heads and bodies in Markdown: input, then events with offsets                       | 270: 178 requests, 88 responses, 4 URLs                            | MIT          | The best parser vectors; the lenient variants show what each tolerance lets through                   |
| [http-desync-guardian `tests/`][guardian] | YAML requests with a verdict (compliant, acceptable, ambiguous, severe) and a reason         | 162                                                                | Apache-2.0   | Second opinion on framing headers, by the authors of a production load balancer                       |
| [Http11Probe JSON report][h11p-json]      | The raw request of every case, with the RFC section and level                                | 261                                                                | MIT          | Export once, check in, replay against the parser. The report cuts payloads at [8,192 bytes][h11p-cut] |
| [WPT `fetch/h1-parsing`][wpt-h1]          | Raw **responses**: LF, CR, HTAB, SP, NUL and colon at 17 positions, with the expected result | 102 files                                                          | BSD-3-Clause | The best response-side set found                                                                      |
| [WPT `content-lengths.json`][wpt-cl]      | `Content-Length` values in responses                                                         | 35                                                                 | BSD-3-Clause | Lists, signs, duplicates                                                                              |
| [WPT status codes][wpt-status]            | Status lines                                                                                 | 16                                                                 | BSD-3-Clause | Shows how tolerant browsers are: `0`, `077` and `999` are accepted                                    |
| [hpack-test-case][hpack-tc]               | 32 header "stories" encoded by 14 encoders                                                   | 47,142 encoded blocks                                              | MIT          | Decoder correctness; 62 table resizes in one directory. **No negative cases**                         |
| [http2-frame-test-case][frame-tc]         | Single frames as hexadecimal and JSON                                                        | 34, of which 22 errors with the codes allowed                      | MIT          | Frame codec; silent about sequences of frames                                                         |
| [structured-field-tests][sf-tc]           | Items, lists, dictionaries, RFC 9651 dates and display strings                               | 2,162                                                              | BSD-3-Clause | `Priority`, `Cache-Status` and similar fields                                                         |
| [WPT `url/resources`][wpt-url]            | URL parsing, setters, IDNA                                                                   | 915 parse cases (275 failures), 284 setter cases, 2,676 IDNA cases | BSD-3-Clause | Describes the browser URL standard, not RFC 3986; see [URL parsing](./client-policy.md#url-parsing)   |
| [Public Suffix List][psl]                 | Domain and registrable part                                                                  | 78 checks                                                          | MPL-2.0      | Cookie domain rules                                                                                   |
| [x509-limbo][limbo]                       | Certificate chains with the expected verdict                                                 | 9,810 (9,572 from BetterTLS); 41.8 MB of JSON                      | Apache-2.0   | Tests the TLS backend; run as a job, do not vendor                                                    |
| [Wycheproof][wycheproof]                  | Cryptographic primitives                                                                     | 145,424 in 359 files                                               | Apache-2.0   | Not ours: the TLS library's duty                                                                      |

HTTP Garden's code is GPL-3.0 and must not be copied. Its [list of bugs found][garden-trophies] (48 in servers, about 24 in proxies) is a description of facts and can be turned into inputs of our own; several are in the probe below.

### Fuzzing corpora

Seeds are data and save the fuzzer its first hours. H2O keeps [1,972 HTTP/1 and 1,272 HTTP/2 inputs][h2o-corpus], nghttp2 [136 sessions][ng-corpus], and Envoy [72 HTTP/1 connections and 28 HTTP/2 ones][envoy-corpus] in a textual protocol buffer. The Go, llhttp, curl, HAProxy, nginx, Varnish and Apache httpd projects are also built by [OSS-Fuzz][ossfuzz]; hyper and h2 have no directory there at the reviewed revision.

### Not a conformance suite

- **cache-tests** says so: "passing all of the tests currently means nothing" ([README][cache-quote]). It maps behaviour, which is useful for a cache and noise for anything else.
- **[HttpArena][arena]** is a benchmark with some protocol checks; see [benchmarks](./benchmarks.md).
- **Rapid reset scripts** are single-purpose programs published with the CVEs. None of those found covers `CONTINUATION` floods or MadeYouReset, and none has assertions. Envoy's [flood integration tests][envoy-flood] (56 cases) are the best written list of what to test.

---

## Runs

All on loopback, x86_64 Linux. The numbers are conformance results, not performance.

### h2spec against four servers

| Server               | Passed     | Failed | Time   |
| -------------------- | ---------- | -----: | ------ |
| H2O, rolling 2025-11 | 146 of 147 |      1 | 0.04 s |
| HAProxy 3.2.9        | 143 of 147 |      4 | 6.0 s  |
| nghttpd 1.70.0       | 136 of 147 |     11 | 20.0 s |
| nginx 1.28.3         | 118 of 147 |     29 | 54.3 s |

`h2spec -S -h 127.0.0.1 -p PORT`, cleartext with prior knowledge. The exit status is 1 [if anything fails][h2spec-exit]. The time is set by the failures, because most of them are a wait of the default 2 s for an answer that does not come. A run without failures takes well under a second and is cheap enough for every commit.

What the failures mean:

- **nginx, 13 of 29** are malformed requests (uppercase names, missing or repeated pseudo-headers, connection-specific fields). nginx answers each with its own 400 page. That is what RFC 9113 now recommends, and h2spec counts it as a failure.
- **nginx, 8 of 29** are deviations from RFC 9113.
- **nginx, frame size.** nginx advertises the largest legal `SETTINGS_MAX_FRAME_SIZE`, [2^24 − 1][ngx-maxframe]. One case sends about 20 KiB of headers on the assumption that this is too much; the other needs a frame of 2^24 octets, which the 24-bit length cannot express.
- **nghttpd, closed streams.** Frames after `END_STREAM` or `RST_STREAM` are dropped in silence. Allowed; see below.
- **HAProxy** answered from a rule without reading the body, so its failures may say more about the test setup than about HAProxy.
- **H2O** closed the connection on an invalid preface with an HTTP/1 answer.

### h2spec verdicts that are wrong under RFC 9113

h2spec cites RFC 7540 in 29 places and RFC 9113 nowhere.

| h2spec case                                | Expects                                                                     | RFC 9113                                                                                                                                                                 |
| ------------------------------------------ | --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 8.1.2, 8.1.2.1, 8.1.2.2, 8.1.2.3, 8.1.2.6  | `RST_STREAM`, `GOAWAY` or a closed connection ([verifier][h2spec-verifier]) | "a server MAY send an HTTP response prior to closing or resetting the stream" ([§8.1.1][r9113-811]); a field violation SHOULD produce a 400 ([§8.2.1][r9113-821])        |
| 5.1 closed, cases 8, 9, 11, 12; 6.1 case 2 | An error for late frames                                                    | After sending `RST_STREAM` an endpoint must be ready for late frames, "minimally process and then discard" them; for older streams the error is a MAY ([§5.1][r9113-51]) |
| 5.3.1, a stream that depends on itself     | `PROTOCOL_ERROR`                                                            | The rule is gone with the priority scheme ([§5.3.2][r9113-532])                                                                                                          |
| 3.5 case 2, invalid preface                | `GOAWAY` or close                                                           | Correct for an HTTP/2-only port. A port that also speaks HTTP/1.1 answers in HTTP/1.1, and the frame reader fails                                                        |
| 4.2 case 3, large `HEADERS`                | `FRAME_SIZE_ERROR` for about 20 KiB                                         | Only if the server advertised less                                                                                                                                       |
| 5.1 cases 5 and 6, 6.9.1 case 3            | An error on a half-closed stream                                            | Correct, but it races: a server that has already answered sees a closed stream, where silence is allowed. Point h2spec at a handler that answers slowly                  |

`PRIORITY` on stream 0 (6.3 case 1) looks obsolete and is not: it is still a `PROTOCOL_ERROR` ([§6.3][r9113-63]), and so is the frame size check of `PRIORITY` a stream error. nghttp2 no longer enforces the former.

Netty documents the same friction by [excluding 16 cases][netty-excludes] in its build. The right shape for us is a checked-in list of expected failures, each with its RFC 9113 sentence, and a job that fails when the list and the run differ in either direction.

What h2spec does not test at all: disagreement of `Host` and `:authority`, field value validation, extended CONNECT, RFC 9218 priorities, floods and limits, graceful shutdown, or anything that needs two connections.

### h2specd against two clients

`h2specd -f PORT --exec 'curl -s -m 3 -o /dev/null --http2-prior-knowledge'`. It opens [one port per case, runs the command with the URL appended and waits up to 3 s][h2specd-exec].

| Client        | Passed   | Failed | Time  | Failing cases                                                                                      |
| ------------- | -------- | -----: | ----- | -------------------------------------------------------------------------------------------------- |
| curl 8.22.0   | 54 of 57 |      3 | 3.3 s | `PRIORITY` on stream 0; window overflow on the connection (wrong code) and on a stream (closed)    |
| nghttp 1.70.0 | 53 of 57 |      4 | 2.2 s | `PRIORITY` on stream 0; an oversized `DATA` frame; stream window overflow; one `CONTINUATION` case |

Practical notes. The function that runs the cases [returns `nil` whatever happened][h2specd-nil], so the exit status is 0. H2O's build shows the way: its [test][h2o-h2specd] checks that the output does not contain `Failures:`. Consecutive runs need another port base, because the old ports are still in use. The command is split at spaces, so arguments cannot hold any. Section 8 of the RFC is not covered: a malformed response, a wrong `content-length` or a bad status never appears.

### Http11Probe against three servers

`dotnet Http11Probe.Cli.dll --host … --port … --timeout 2 --output report.json`

| Server                       | Pass | Warning | Fail | Score printed | Time   |
| ---------------------------- | ---: | ------: | ---: | ------------- | ------ |
| nginx 1.28.3                 |  145 |      42 |   19 | 187 of 206    | 50.9 s |
| H2O, rolling 2025-11         |  119 |      22 |   65 | 141 of 206    | 53.3 s |
| `sparkles:http`, `64eedfcde` |   65 |      61 |   80 | 126 of 206    | 92.5 s |

- **The score counts a warning as a pass.** Read the three columns, not the score.
- **It measures a test application, not a parser.** The suite expects `GET /`, a `POST` that echoes, and `/echo`. H2O was configured with static files only, and most of its 65 failures follow from that.
- **The exit status is always 0.** The verdicts are in the JSON report.
- **It runs an untrusted amount of your code.** The README asks for a memory limit on the server: "a malformed request can leave a server allocating memory without end" ([README][h11p-mem]). That applies to our server today, whose head buffer grows without bound.
- **One of its expectations is too soft.** A bare LF inside a chunk line is rated [MAY accept][h11p-lf], citing RFC 9112 §2.2. That section covers the start-line and fields. [Erratum 7633][errata7633], which asked for the same tolerance in chunk framing, was rejected because the omission is intentional.

For `sparkles:http` 57 of the 80 failures are in the smuggling category. The rest includes a lost pipelined request, a body in the answer to `HEAD`, no `Date`, no check of `Host`, and `CONNECT` answered with 200.

### The parser alone

[`baseline-probe.d`](./baseline-probe.d) feeds 48 request heads to `parseRequest` and prints what the parser decided next to what the RFC asks. It exits 0, because it records the state of the code and is not a gate. A selection of its output, with the columns narrowed:

```text
     case                input                                            sparkles:http   RFC                         level   section
ok   control-post        Content-Length: 5                                accept, body 5  accept, body 5              MUST    9112 6.2
GAP  te-chunked          Transfer-Encoding: chunked                       accept, body 0  accept, chunked             MUST    9112 6.1
GAP  te-and-cl           Content-Length: 5\r\nTransfer-Encoding: chunked  accept, body 5  reject, or chunked + close  MUST    9112 6.3
GAP  cl-twice-differ     Content-Length: 5\r\nContent-Length: 6           accept, body 5  reject                      MUST    9112 6.3
GAP  cl-underscore       Content-Length: 1_0                              accept, body 1  reject                      MUST    9112 6.3
GAP  cl-overflow         Content-Length: 18446744073709551621             accept, body 0  reject                      MUST    9110 8.6
GAP  name-space-colon    Content-Length : 5                               accept, body 0  reject                      MUST    9112 5.1
GAP  value-bare-lf       X: a\nTransfer-Encoding: chunked                 accept, body 0  reject or repair            MUST    9110 5.5
GAP  host-twice          Host: i                                          accept, body 0  reject                      MUST    9112 3.2
GAP  line-bare-lf        GET / HTTP/1.1\nHost: h\n\n                      wait for more   accept or reject            MAY     9112 2.2

MUST    28 gaps in 32 cases
SHOULD  11 gaps in 14 cases
MAY      1 gaps in  2 cases
```

Two causes explain most rows: `Transfer-Encoding` is never looked at, and an unreadable `Content-Length` counts as zero instead of as an error. Either turns the body into the next request, because the server also does not drain bodies.

---

## Coverage

● good, ◐ partly, blank: nothing. "Ours" is what has to be written.

| Requirement class                            | h2spec | h2specd | Http11Probe | Garden | llhttp, guardian | WPT vectors | hpack, frame | curl tests | Ours                                     |
| -------------------------------------------- | :----: | :-----: | :---------: | :----: | :--------------: | :---------: | :----------: | :--------: | ---------------------------------------- |
| HTTP/1.1 request head                        |        |         |      ●      |   ●    |        ●         |             |              |            | vectors in unittests                     |
| Request framing and smuggling                |        |         |      ●      |   ●    |        ●         |             |              |            | vectors; differential run                |
| HTTP/1.1 **response** head                   |        |         |             |        |        ◐         |      ●      |              |     ◐      | vectors; property tests                  |
| Response framing: close, HEAD, 1xx, 204, 304 |        |         |             |        |        ◐         |             |              |     ◐      | **all combinations, scripted**           |
| Chunked coding, extensions, trailers         |        |         |      ◐      |   ●    |        ●         |             |              |            | split at every byte                      |
| HTTP/2 frame syntax                          |   ●    |    ●    |             |        |                  |             |      ●       |            | —                                        |
| HTTP/2 stream states                         |   ●    |    ◐    |             |        |                  |             |              |            | model-based test                         |
| HTTP/2 message semantics, server             |   ●    |         |             |        |                  |             |              |            | expected-failure list                    |
| HTTP/2 message semantics, **client**         |        |         |             |        |                  |             |              |     ◐      | **scripted server**                      |
| HPACK, valid input                           |   ◐    |    ◐    |             |        |                  |             |      ●       |            | —                                        |
| HPACK, invalid or hostile input              |   ◐    |         |             |        |                  |             |              |            | **vectors and a fuzzer**                 |
| Flow control under load, stalls              |   ◐    |    ◐    |             |        |                  |             |              |     ◐      | **virtual time**                         |
| Limits and floods                            |        |         |      ◐      |        |                  |             |              |            | **one test per row of the limits table** |
| Connection reuse and its refusal             |        |         |      ◐      |        |                  |             |              |     ●      | **pool tests**                           |
| Retry and replay                             |        |         |             |        |                  |             |              |     ◐      | **pool tests**                           |
| Cancellation at every await point            |        |         |             |        |                  |             |              |            | **only ours**                            |
| Timeouts and deadlines                       |        |         |             |        |                  |             |              |     ◐      | **only with `TestClock`**                |
| Graceful shutdown                            |        |         |             |        |                  |             |              |     ◐      | **scripted**                             |
| Redirects, credentials, cookies              |        |         |      ◐      |        |                  |      ◐      |              |     ●      | table tests from the curl advisories     |

The empty cells are not at the edges. Client-side HTTP/2 semantics, cancellation, timeouts, limits and the decision to reuse a connection are where the [curl](./curl.md), [Mint](./sans-io.md) and [undici](./javascript.md) advisories of 2026 are, and no public suite reaches them.

Two suites come close, and both are worth reading as lists of requirements even though they cannot be run against us. Go's [`transport_test.go`][go-h2-test] has 163 tests of an HTTP/2 client against a scripted server, and curl's [`tests/http`][curl-pytest] covers interrupted transfers, `GOAWAY`, stuttering servers, reuse and shutdown.

---

## What we have to write

1. **A scripted peer.** One small script type (expect these bytes, send those, wait, close, reset) that runs in both roles over the test network. It replaces VTest without its C runtime, and with virtual time a 60 s timeout costs nothing. h2specd's 57 cases, WPT's 102 responses and the threats in [security](./security.md) become scripts.

   The test network needs work first. [`SimNet`][simnet] accepts every write in full and at once, buffers without limit, has no latency, and cannot express a reset that differs from a half-close. As it stands it cannot show a short write, a peer that does not read, or a zero-window stall, which are half of the threats.

2. **Split invariance.** For every vector: the result must be the same for one read, for one byte per read, and for each of the possible two-part splits. A sans-I/O core makes this a loop around the existing vectors. If the test also counts the bytes examined, it bounds repeated scanning.

3. **Differential runs.** Http11Probe's 261 requests and a grammar-based generator, given to our parser and to h11, llhttp and nghttp2, all of which link or run locally. Any input we accept and a strict parser refuses is a finding until explained. The HTTP Garden is the same idea across 36 servers; run it by hand before a release, and add `sparkles:http` as one of its images. It covers requests only. [HDHunter][hdhunter] (USENIX Security 2025) extended the method to responses and reports 17 new vulnerabilities in 19 implementations; the conference page links no code.

4. **Fuzz targets.** LDC in the development shell can build them today. A nine-line `LLVMFuzzerTestOneInput` around `parseRequest`, compiled with `ldc2 -fsanitize=fuzzer,address`, needs no extra package, and with an empty corpus and seed 1 it found a header value with an LF inside in 0.08 s. Wanted targets: request head, response head, chunked decoder, HPACK decoder, HTTP/2 connection in each role (with the fuzzer choosing the read sizes), and an encode-decode round trip. The invariant matters more than the crash: no accepted value contains CR, LF or NUL; the decoder's memory stays below the configured limit; no input makes the engine wait when the message is complete.

5. **A cancellation sweep.** Run each scenario once and count its suspension points, then run it again once per point and cancel there. After each run: no leaked buffer, no socket in the pool that has unread bytes, every pending operation completed. The deterministic executor makes the sweep exhaustive.

---

## How each one plugs in

| Layer                             | Suites                                                                                                                    | Where                   | Network              |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------- | ----------------------- | -------------------- |
| `unittest`, vendored vectors      | llhttp, guardian, Http11Probe export, WPT responses, frame and structured-field cases, a slice of HPACK                   | `dub test`, every run   | none                 |
| `unittest`, through a flake input | the full hpack-test-case and URL data, by [`$SPARKLES_FLAKE_INPUT_…`](../../guidelines/AGENTS.md#flake-input-store-paths) | `dub test`              | none                 |
| `@slow` test, external process    | h2spec, h2specd, Http11Probe, with a list of expected failures                                                            | a CI job; loopback only | none after the build |
| Scheduled job                     | fuzzers with a kept corpus, the differential run, x509-limbo against the TLS backend                                      | nightly                 | none                 |
| By hand, before a release         | HTTP Garden, HTTP Request Smuggler against a real proxy chain, testssl.sh                                                 | a workstation           | Docker               |

Order of adoption. h2spec and the llhttp vectors first, because both take under a second and find real errors. The WPT responses and h2specd when the client exists. Http11Probe when the server has an echo route. BoGo only if a [TLS engine](./tls.md) is written here; for a wrapped library the library's own run is the evidence.

---

## Claims that do not hold

- _"h2spec is a server-only tool."_ `h2specd` is in the same repository, and [H2O][h2o-h2specd] uses it against its client.
- _"nginx fails h2spec, so its HTTP/2 is not conformant."_ Eight of the 29 failures are deviations from RFC 9113. The rest are allowed answers, races, or artefacts of the test.
- _"A server that passes h2spec is hardened."_ H2O passed 146 of 147 cases, and published [22 advisories](./h2o.md) on one day in December 2026.
- _"Http11Probe scores compliance."_ Its score adds warnings to passes; `sparkles:http` scores 61 % with 65 clean passes out of 206.

## Open questions

1. h2spec has had no commit since June 2022. Fork it and correct the expectations for RFC 9113, use the `httpwg` crate, or port the 57 + 147 cases to the scripted peer, where they also gain virtual time and a debugger?
2. How should `SimNet` model a transport: a bounded pipe with a configurable segment size is enough for flow control, but reset semantics differ between Linux, macOS and Windows.
3. Are the expected failures kept per server role only, or also per limit profile, since a strict profile refuses inputs that h2spec expects to be served?

---

## Not verified

- The HTTP Garden, tlsfuzzer, BoGo, cache-tests, VTest and testssl.sh were read, not run.
- BoGo's total number of cases: most are generated at start-up.
- Whether the HAProxy failures above persist with a real backend.

## Sources

Suites were read at the revisions in the links below. Runs were made with h2spec and h2specd built from `af83a65f` with Go 1.17.5, and Http11Probe built from `3aec4fa0` with .NET SDK 10.0.202.

<!-- References -->

[arena]: https://github.com/MDA2AV/HttpArena/tree/abf96858a9175b92688c9521466f0ed1e55b30cd
[badssl]: https://github.com/chromium/badssl.com/tree/bfc80f7c2bf0873e2fdc9ba79f38a5afd93570fb
[bogo-port]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/ssl/test/PORTING.md
[bogo]: https://github.com/google/boringssl/tree/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/ssl/test/runner
[cache-quote]: https://github.com/http-tests/cache-tests/blob/39450150029596b5da5bb4a380d91e06c9844faa/README.md#L34
[cache]: https://github.com/http-tests/cache-tests/tree/39450150029596b5da5bb4a380d91e06c9844faa
[curl-pytest]: https://github.com/curl/curl/tree/eae1026b77ead7f33425e03b678f4afe42a10294/tests/http
[curl-tests]: https://github.com/curl/curl/tree/eae1026b77ead7f33425e03b678f4afe42a10294/tests/data
[dart]: https://github.com/dart-lang/http/tree/3dff6d3baae03f091b9ca615fc281d12fd4efbfd/pkgs/http_client_conformance_tests
[envoy-corpus]: https://github.com/envoyproxy/envoy/tree/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/test/common/http
[envoy-flood]: https://github.com/envoyproxy/envoy/blob/5c9134cb42dcf8296e4bfa0d37911f32ab12df74/test/integration/http2_flood_integration_test.cc
[errata7633]: https://www.rfc-editor.org/errata/eid7633
[frame-tc]: https://github.com/http2jp/http2-frame-test-case/tree/5c67db0d4d68e1fb7d3a241d6e01fc04d981f465
[garden-trophies]: https://github.com/narfindustries/http-garden/blob/b417e806c1b15e8ea0b9312f81a91fbdcbc7a83e/TROPHIES.md
[garden]: https://github.com/narfindustries/http-garden/tree/b417e806c1b15e8ea0b9312f81a91fbdcbc7a83e
[go-h2-test]: https://github.com/golang/net/blob/763a1cdc5d04a9e38080f17a2b4886f59e39d8d7/http2/transport_test.go
[guardian]: https://github.com/aws/http-desync-guardian/tree/e1614877f264e484f63bb04381806b700ed97680/tests
[h11p-cut]: https://github.com/MDA2AV/Http11Probe/blob/3aec4fa002941f09ef474753d9300f7717a5a8a5/src/Http11Probe/Runner/TestRunner.cs#L117
[h11p-json]: https://github.com/MDA2AV/Http11Probe/blob/3aec4fa002941f09ef474753d9300f7717a5a8a5/src/Http11Probe.Cli/Reporting/JsonReporter.cs#L46
[h11p-lf]: https://github.com/MDA2AV/Http11Probe/blob/3aec4fa002941f09ef474753d9300f7717a5a8a5/src/Http11Probe/TestCases/Suites/SmugglingSuite.cs#L970-L977
[h11p-mem]: https://github.com/MDA2AV/Http11Probe/blob/3aec4fa002941f09ef474753d9300f7717a5a8a5/README.md#L90
[h11p]: https://github.com/MDA2AV/Http11Probe/tree/3aec4fa002941f09ef474753d9300f7717a5a8a5
[h2o-corpus]: https://github.com/h2o/h2o/tree/52a347613224200d184b8272815bc5fa8cdd5878/fuzz
[h2o-h2specd]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/t/40http2-h2spec-client.t#L14-L15
[h2spec-exit]: https://github.com/summerwind/h2spec/blob/af83a65f0b6273ef38bf778d400d98892e7653d8/cmd/h2spec/h2spec.go#L149-L152
[h2spec-verifier]: https://github.com/summerwind/h2spec/blob/af83a65f0b6273ef38bf778d400d98892e7653d8/spec/verifier.go#L94-L138
[h2spec]: https://github.com/summerwind/h2spec/tree/af83a65f0b6273ef38bf778d400d98892e7653d8
[h2specd-exec]: https://github.com/summerwind/h2spec/blob/af83a65f0b6273ef38bf778d400d98892e7653d8/spec/specd.go#L155-L190
[h2specd-main]: https://github.com/summerwind/h2spec/tree/af83a65f0b6273ef38bf778d400d98892e7653d8/client
[h2specd-nil]: https://github.com/summerwind/h2spec/blob/af83a65f0b6273ef38bf778d400d98892e7653d8/h2spec.go#L71-L104
[ha-regtests]: https://github.com/haproxy/haproxy/tree/a70b65ade6dce414de684b04a53d1cff3920d320/reg-tests
[hdhunter]: https://www.usenix.org/conference/usenixsecurity25/presentation/mu
[hpack-tc]: https://github.com/http2jp/hpack-test-case/tree/8a1406e7d14bfcb6c046021f13cc15cfb162726d
[hrs]: https://github.com/PortSwigger/http-request-smuggler/tree/3ecb1afa6a1d21ef1ec4e6eb1337818b53a2b4c0
[httplint]: https://github.com/mnot/httplint/tree/dcc3580573f3c21efe5d6034d00ae023214e6ef6
[httpwg]: https://docs.rs/crate/httpwg/0.2.7
[ietf-suite]: https://lists.w3.org/Archives/Public/ietf-http-wg/2024AprJun/0065.html
[limbo]: https://github.com/C2SP/x509-limbo/tree/2f39cd2649935536ee189d3bdac9fa3e46288543
[llhttp-tests]: https://github.com/nodejs/llhttp/tree/a3fe8677cf6ce7a01df77013df69367ec3f95faa/test
[netty-excludes]: https://github.com/netty/netty/blob/715c7f8642ee1ba1093f313abec27813b4fb77f7/testsuite-http2/pom.xml#L94-L111
[ng-corpus]: https://github.com/nghttp2/nghttp2/tree/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/fuzz/corpus
[ngx-maxframe]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v2/ngx_http_v2.c#L2855-L2858
[ossfuzz]: https://github.com/google/oss-fuzz/tree/e151241db18808deaa2fd83cdeccc11b6a6def4a/projects
[psl]: https://github.com/publicsuffix/list/tree/fb7b2f6c14cfb03225337305b59adbc9a0fadc1e/tests
[r9113-51]: https://www.rfc-editor.org/rfc/rfc9113#section-5.1
[r9113-532]: https://www.rfc-editor.org/rfc/rfc9113#section-5.3.2
[r9113-63]: https://www.rfc-editor.org/rfc/rfc9113#section-6.3
[r9113-811]: https://www.rfc-editor.org/rfc/rfc9113#section-8.1.1
[r9113-821]: https://www.rfc-editor.org/rfc/rfc9113#section-8.2.1
[redbot]: https://github.com/mnot/redbot/tree/76e3e76a26f6e48470f218738b832880d044efb3
[sf-tc]: https://github.com/httpwg/structured-field-tests/tree/d2631437ac370a3a231be9f1d71aa8bfbf91a007
[simnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L87-L143
[smuggler]: https://github.com/defparam/smuggler/tree/2be871e6151ce85167a277fab21c74c851d8b20b
[testssl]: https://github.com/testssl/testssl.sh/tree/2adaa164e05fe8b9132b1f94dad7d76713e71226
[tlsfuzzer]: https://github.com/tlsfuzzer/tlsfuzzer/tree/51aad6e9ae42f5b045fa9b76129fe0746631784d
[vtest]: https://github.com/vtest/VTest2/tree/628623a81cee3f296c2bb116442692ee9690d872
[wpt-cl]: https://github.com/web-platform-tests/wpt/blob/5b995ec7ca0b229bebf7af721340a314fd28cf3b/fetch/content-length/resources/content-lengths.json
[wpt-h1]: https://github.com/web-platform-tests/wpt/tree/5b995ec7ca0b229bebf7af721340a314fd28cf3b/fetch/h1-parsing
[wpt-status]: https://github.com/web-platform-tests/wpt/blob/5b995ec7ca0b229bebf7af721340a314fd28cf3b/fetch/h1-parsing/status-code.window.js
[wpt-url]: https://github.com/web-platform-tests/wpt/tree/5b995ec7ca0b229bebf7af721340a314fd28cf3b/url/resources
[wpt]: https://github.com/web-platform-tests/wpt/tree/5b995ec7ca0b229bebf7af721340a314fd28cf3b
[wycheproof]: https://github.com/C2SP/wycheproof/tree/cb2308fa39a7451e03405ef4796d62dc9924d82d
