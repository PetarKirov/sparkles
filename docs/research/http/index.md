# HTTP/1.1 and HTTP/2

A survey of how HTTP clients and servers are built, broken and measured in 2026. It prepares `sparkles:http`: a client first and then a server, in D, `@nogc nothrow`, on the completion-based loop of [`sparkles:event-horizon`](../../specs/event-horizon/SPEC.md).

The survey answers five questions:

1. **What does a correct implementation decide, and where do real ones differ?** Message framing, HPACK, flow control, reuse and retry. See the [comparison](./comparison.md).
2. **What goes wrong?** Which bugs of the last years came back in project after project, and which rule or limit prevents each. See [security](./security.md).
3. **Which shape fits a completion loop with owned buffers?** No surveyed implementation has that model from socket to API. See [sans-I/O cores](./sans-io.md) and [kernel I/O](./kernel-io.md).
4. **How fast is the state of the art, and what decides it?** Across languages, for servers from published data and for clients from our own runs. See [benchmarks](./benchmarks.md) and [measurements](./measurements/index.md).
5. **What can hold an implementation to account?** Conformance suites, vectors, fuzzing and simulated networks. See [conformance suites](./conformance-suites.md).

> **Scope.** HTTP/1.1, HTTP/2, HTTP/3 with the QUIC transport under it, TLS from the caller's side, the layers between a URL and a socket, and the serving of static files. The event loops themselves are covered by the [async I/O survey](../async-io/index.md).

> **Precedence.** Each deep-dive cites source lines at a pinned commit. Where this page or the comparison shortens something, the deep-dive is right.

**Last reviewed:** December 30, 2026. Implementations were read at their development heads of that month.

---

## What it found

- **Correctness is a small table, applied without exceptions.** Every request smuggling bug in the survey departs from the eight ordered rules for body length. Being strict costs no speed.
- **The hard bugs are not in parsing.** The 2026 advisories of curl, undici, Mint and Envoy are mostly about reuse, cancellation, accounting and limits: the states between two requests. Test suites rarely reach them.
- **Limits must count work.** A stream that is reset, a frame without content and a field without a value all cost memory and time and hardly any octets.
- **Reuse is worth more than a fast parser.** The largest documented gain came from sharing a connection pool. On a warm connection the kernel is most of the cost.
- **Nobody has compared HTTP clients across languages** with one method, so this survey did.
- **Sparkles starts with an advantage in the difficult part**, with structured cancellation and virtual time, **and far behind in the easy part**: the present parser accepts messages it must refuse.
- **HTTP/3 is mostly QUIC**: about ten thousand lines for a client, against a thin layer above them. Few of the hosts our own programs call offer it today.
- **Zero copy ends where user-space TLS begins.** It pays for large cleartext bodies on a real network card and nowhere else.

---

## Master catalog

### Implementations

| Subject                        | Language              | What it is                                       | Why it is here                                                         |
| ------------------------------ | --------------------- | ------------------------------------------------ | ---------------------------------------------------------------------- |
| [nginx](./nginx.md)            | C                     | Origin server, proxy                             | Bounded resources, and a long public record of what still went wrong   |
| [H2O](./h2o.md)                | C                     | Origin server, proxy, picohttpparser             | Late choice of data, constant-time scheduling, the reset budget        |
| [HAProxy](./haproxy.md)        | C                     | Proxy                                            | One message type for all versions, the glitch counter, reuse reasoning |
| [curl](./curl.md)              | C                     | Client                                           | The richest record of client vulnerabilities                           |
| [nghttp2](./nghttp2.md)        | C                     | HTTP/2 library                                   | The reference engine without I/O, and a possible backend               |
| [Envoy](./envoy.md)            | C++                   | Proxy                                            | Complete backpressure, flood accounting, a taxonomy of timeouts        |
| [hyper](./hyper.md)            | Rust                  | Client and server with `h2`, `httparse`          | Strict framing, a stream store without allocation, pools rethought     |
| [Pingora](./pingora.md)        | Rust                  | Proxy library                                    | A pool shared by threads, and smuggling bugs explained in public       |
| [Go](./go.md)                  | Go                    | `net/http`, `fasthttp`                           | Blocking style over readiness, retry classification                    |
| [.NET](./dotnet.md)            | C#                    | Kestrel, `SocketsHttpHandler`                    | Three revisions of one pool with measurements                          |
| [Java](./java.md)              | Java                  | Netty, the JDK client                            | Limits as decorators, reference counts, framing decided in one place   |
| [JavaScript](./javascript.md)  | TypeScript, C++, Rust | Node.js, llhttp, undici, uWebSockets, Bun        | A generated parser, and the holes in idle reuse                        |
| [Sans-I/O cores](./sans-io.md) | several               | h11, h2, httpun, Mint, Warp, rustls, quinn-proto | Eight ways to separate protocol from I/O                               |
| [D packages](./d-landscape.md) | D                     | sixteen packages                                 | What exists, and the gap                                               |

### Topics

| Topic                                             | Question                                                              |
| ------------------------------------------------- | --------------------------------------------------------------------- |
| [HTTP/1.1 parsing](./http1-parsing.md)            | 21 decisions, six parsers, and measured scanning techniques           |
| [HPACK](./hpack.md)                               | Decoder designs, encoder policy, limits                               |
| [TLS](./tls.md)                                   | Which library, through which interface, and its traps                 |
| [Name resolution](./name-resolution.md)           | From a name to a connected socket                                     |
| [Kernel I/O](./kernel-io.md)                      | Which operating system features change the cost of a request          |
| [Client policy](./client-policy.md)               | Redirects, retries, cookies, proxies, address filters, decoding, URLs |
| [Security](./security.md)                         | Threats, rules, and one table of limits                               |
| [HTTP/3](./http3.md)                              | Frames, QPACK, how a client finds HTTP/3, and whether it pays         |
| [QUIC transport](./quic.md)                       | What an endpoint must decide, remember and bound                      |
| [QUIC implementations](./quic-implementations.md) | Nine stacks, and whether to bind one or write one                     |
| [UDP](./udp-io.md)                                | Offloads, options and pacing on three systems                         |
| [Zero copy](./zero-copy.md)                       | What `io_uring` can save, where it cannot, and one receive interface  |
| [Platforms](./platforms.md)                       | Linux, macOS and Windows: what runs, what is broken, what is missing  |
| [Static files](./static-files.md)                 | Twelve file servers: containment, validators, ranges, defaults        |
| [Conformance suites](./conformance-suites.md)     | What can be run, and what is left to write                            |
| [Benchmarks](./benchmarks.md)                     | Published numbers, and how far to trust them                          |
| [Measurements](./measurements/index.md)           | Our own runs, with the harness                                        |

### Synthesis

| Page                                        | Content                                                   |
| ------------------------------------------- | --------------------------------------------------------- |
| [Concepts](./concepts.md)                   | The vocabulary                                            |
| [Comparison](./comparison.md)               | Agreement, differences, delta to Sparkles, open questions |
| [Sparkles baseline](./sparkles-baseline.md) | What exists here today, and what must change              |

---

## Runnable programs

All are single-file D programs, and each states what it asserts. `ci examples standalone` runs them.

| Program                                                                                                                                       | Shows                                                                                 |
| --------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------- |
| [`baseline-probe.d`](./baseline-probe.d)                                                                                                      | 48 request heads, today's decision beside the RFC's                                   |
| [`header-scan.d`](./codec-experiments/header-scan.d)                                                                                          | Five head parsers checked against each other, then timed                              |
| [`huffman-decode.d`](./codec-experiments/huffman-decode.d)                                                                                    | Eight HPACK Huffman decoders, checked, then timed warm and cold                       |
| [`memory-handshake.d`](./tls-experiments/memory-handshake.d)                                                                                  | A TLS handshake over caller-owned memory, with every allocation counted               |
| [`misuse.d`](./tls-experiments/misuse.d), [`verify-hostname.d`](./tls-experiments/verify-hostname.d)                                          | The ways to use libssl wrongly                                                        |
| [`ring-echo.d`](./tls-experiments/ring-echo.d)                                                                                                | TLS over `event-horizon`, and that libssl performs no I/O                             |
| [`thread-scaling.d`](./tls-experiments/thread-scaling.d), [`ktls-probe.d`](./tls-experiments/ktls-probe.d)                                    | Contention inside libssl; kernel TLS under `io_uring`                                 |
| [`qpack-cost.d`](./h3-experiments/qpack-cost.d)                                                                                               | What HTTP/3 loses without a dynamic table, with nghttp3 as the oracle                 |
| [`tls-handshake.d`](./quic-experiments/tls-handshake.d), [`openssl-interop.d`](./quic-experiments/openssl-interop.d)                          | QUIC handshakes over two TLS libraries, then against OpenSSL's own stack              |
| [`packet-protection.d`](./quic-experiments/packet-protection.d)                                                                               | QUIC packet protection against the vectors of RFC 9001, then timed                    |
| [`send-zc.d`](./io-experiments/send-zc.d), [`file-send.d`](./io-experiments/file-send.d), [`recv-buffers.d`](./io-experiments/recv-buffers.d) | The cost of zero-copy sends, of sending files, and of buffer rings                    |
| [`zcrx.d`](./io-experiments/zcrx.d), [`lent-slices.d`](./io-experiments/lent-slices.d), [`run-in-vm.d`](./io-experiments/run-in-vm.d)         | Zero-copy receive in a virtual machine; one consumer over three kinds of memory       |
| [`udp-offload.d`](./io-experiments/udp-offload.d), [`udp-options.d`](./io-experiments/udp-options.d)                                          | UDP batching timed, and every socket option QUIC needs                                |
| [`loop-verbs.d`](./platform-experiments/loop-verbs.d), [`socket-semantics.d`](./platform-experiments/socket-semantics.d)                      | The event loop and the raw socket calls on three systems                              |
| [`paused-verdict.d`](./tls-experiments/paused-verdict.d), [`android-verdict.d`](../../../libs/tls-event-horizon/examples/android-verdict.d)   | A handshake that waits for a verdict from outside; Android's verdict from native code |
| [`trust-store.d`](./platform-experiments/trust-store.d), [`decompress.d`](./platform-experiments/decompress.d)                                | Certificate verdicts from the system; the memory three decompressors take             |
| [`open-cost.d`](./static-experiments/open-cost.d), [`file-changes.d`](./static-experiments/file-changes.d)                                    | Eight ways to open a path safely; which file changes a time stamp misses              |

The harness in [`measurements/`](./measurements/index.md) needs several language toolchains and is run by hand.

---

## Milestones

| Date | Event                                                                                                                                                                               |
| ---- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 2015 | HTTP/2 and HPACK are published ([RFC 7540][r7540], [RFC 7541][r7541])                                                                                                               |
| 2019 | HTTP request smuggling returns as a research topic; the first family of HTTP/2 floods ([security](./security.md#exhaustion-over-http-2))                                            |
| 2022 | The standards are reorganised into semantics and versions ([RFC 9110][r9110], [9112][r9112], [9113][r9113]); the priority tree is deprecated and replaced ([RFC 9218][r9218])       |
| 2023 | Rapid Reset (CVE-2023-44487)                                                                                                                                                        |
| 2025 | MadeYouReset; chunk-extension smuggling in Kestrel (CVE-2025-55315); PortSwigger argues that [HTTP/1.1 must die][ps-die]                                                            |
| 2026 | The HTTP/2 Bomb and zero-window stalls; TLS 1.3 is revised ([RFC 9846][r9846]) and ECH published ([RFC 9849][r9849]); `QUERY` ([RFC 10008][r10008]); TechEmpower ends its benchmark |

---

## Reading paths

- **To write the specification:** [comparison](./comparison.md), [Sparkles baseline](./sparkles-baseline.md), then the "Rules" and "Limits" sections of [security](./security.md#rules-for-the-design).
- **To write the HTTP/1.1 engine:** [concepts](./concepts.md#message-framing), [HTTP/1.1 parsing](./http1-parsing.md), [sans-I/O cores](./sans-io.md), then [hyper](./hyper.md) for the framing tables.
- **To write the HTTP/2 engine:** [nghttp2](./nghttp2.md), [HPACK](./hpack.md), the `h2` part of [hyper](./hyper.md), [HAProxy](./haproxy.md) for windows, [security](./security.md#exhaustion-over-http-2).
- **To write the client:** [client policy](./client-policy.md), [curl](./curl.md) for the pool key, [Go](./go.md) for retries, [.NET](./dotnet.md) for the queue, [name resolution](./name-resolution.md), [TLS](./tls.md).
- **To write the server:** [nginx](./nginx.md), [H2O](./h2o.md), [HAProxy](./haproxy.md), [kernel I/O](./kernel-io.md).
- **To write HTTP/3:** [HTTP/3](./http3.md), [QUIC implementations](./quic-implementations.md#bind-or-write), [QUIC transport](./quic.md#recommended-engine-in-d), [UDP](./udp-io.md#changes-to-event-horizon-in-order).
- **To write the file server:** [static files](./static-files.md#proposal), then [zero copy](./zero-copy.md#files).
- **To change `event-horizon` first:** [platforms](./platforms.md#work-in-order), [UDP](./udp-io.md#changes-to-event-horizon-in-order), [zero copy](./zero-copy.md#recommendations).
- **To test any of it:** [conformance suites](./conformance-suites.md), then the simulated network requirements in the [baseline](./sparkles-baseline.md#before-a-client-can-be-tested).

---

## Sources

- **Standards:** [RFC 9110][r9110], [9111][r9111], [9112][r9112], [9113][r9113], [7541][r7541], [9218][r9218], [6265][r6265], [8305][r8305]. For HTTP/3: [RFC 9114][r9114] and the standards listed in [QUIC transport](./quic.md#sources) and [HTTP/3](./http3.md#sources).
- **Source trees:** pinned in the reference list of each deep-dive.
- **Vulnerabilities:** the projects' own advisories first, NVD second.
- **Related surveys:** [async I/O](../async-io/index.md), [parsing](../parsing/index.md), [algebraic effects](../algebraic-effects/index.md), [iroh](../iroh/index.md).

<!-- References -->

[ps-die]: https://portswigger.net/research/http1-must-die
[r10008]: https://www.rfc-editor.org/rfc/rfc10008
[r6265]: https://www.rfc-editor.org/rfc/rfc6265
[r7540]: https://www.rfc-editor.org/rfc/rfc7540
[r7541]: https://www.rfc-editor.org/rfc/rfc7541
[r8305]: https://www.rfc-editor.org/rfc/rfc8305
[r9110]: https://www.rfc-editor.org/rfc/rfc9110
[r9111]: https://www.rfc-editor.org/rfc/rfc9111
[r9112]: https://www.rfc-editor.org/rfc/rfc9112
[r9113]: https://www.rfc-editor.org/rfc/rfc9113
[r9114]: https://www.rfc-editor.org/rfc/rfc9114
[r9218]: https://www.rfc-editor.org/rfc/rfc9218
[r9846]: https://www.rfc-editor.org/rfc/rfc9846
[r9849]: https://www.rfc-editor.org/rfc/rfc9849
