# Published HTTP Benchmarks

What public benchmarks say about the state of the art in each language ecosystem, how each number was produced, and how much of it a design may rely on.

| Field                 | Value                                                                              |
| --------------------- | ---------------------------------------------------------------------------------- |
| Cross-framework suite | TechEmpower (ended 2026), HttpArena (current), web-frameworks-benchmark            |
| Implementers' numbers | h2o, Pingora, .NET, Netty, Bun, fasthttp, curl, undici                             |
| HttpArena data read   | commit [`abf96858a917`][arena] of December 30, 2026, results files as committed    |
| TechEmpower data read | [Round 23][tfb-r23], raw results `ph.json`                                         |
| Local counterpart     | [Measurements][measurements], which compares **clients**, because nobody else does |

**Last reviewed:** December 30, 2026

---

## Overview

### What it solves

A specification needs targets. This page collects what could serve as one and removes what cannot. Three conclusions carry the rest:

1. **Server throughput is well measured and nearly saturated.** In HttpArena's plain keep-alive test, twelve servers in seven languages lie within 5% of each other. The kernel is the limit, not the parser or the language.
2. **CPU per request at a fixed load is the metric that still separates implementations**, and it transfers between machines far better than peak throughput.
3. **There is no rigorous comparison of HTTP clients across ecosystems.** Every published client number is a project comparing itself with its neighbours, on one core count, usually with an odd workload.

### Design philosophy

Envoy's documentation gives the position this page takes ([FAQ][envoy-faq]):

> _"There is no single QPS, latency or throughput overhead that can characterize a network proxy such as Envoy."_

and the rule most published charts break:

> _"In particular, never measure latency at max load, this is not generally meaningful or reflecting of real system performance; aim to measure below the knee of the QPS-latency curve. Prefer open vs. closed loop load generators."_

Trust levels used below:

| Level  | Meaning                                                                                           |
| ------ | ------------------------------------------------------------------------------------------------- |
| High   | Method, machine and raw data are public; the comparison is like for like                          |
| Medium | Method is public, but the workload is special, or one party tuned its own entry                   |
| Low    | A vendor's or author's own number without raw data, or a workload that does not isolate the claim |

---

## TechEmpower Framework Benchmarks

### Status

The project is over. Its maintainers wrote on March 24, 2026 ([issue 10932][tfb-sunset]):

> _"Today, with a full heart, we're announcing that we're sunsetting the project."_

The repository is archived. [Round 23][tfb-blog], published March 17, 2025, is the last official round. It ran on new hardware with a 40 Gbit/s network, so its numbers cannot be compared with earlier rounds: _"In tests where the network is the limiting factor, the performance improvements have been even more dramatic, reaching up to four times the previous capabilities."_

### What the plaintext test measures

Plaintext is the source of the "millions of requests per second" claims. Three properties make those numbers special:

- **Requests are pipelined sixteen deep.** The harness passes [`16`][tfb-16] to a `wrk` script that [concatenates that many requests][tfb-lua] into one write. No browser and hardly any client library does this ([pipelining][pipelining]). It divides the system calls and packets per request by up to sixteen, which is the cost that dominates a real small request.
- **Concurrency is 256 to 16,384 connections**, driven by a closed loop.
- **The top is the network, not the server.** The four leading entries lie between 28.0 and 28.4 million responses per second. 40 Gbit/s divided by 28.4 million is 176 bytes, about the size of the mandatory response with its framing. The conclusion is ours, but nothing else explains four unrelated servers stopping at one number.

Selected Round 23 values, computed by us as total requests over duration, best concurrency level:

| Implementation                 | Plaintext (pipelined) | JSON (one per round trip) |
| ------------------------------ | --------------------- | ------------------------- |
| `mrhttp`, `faf`, `libreactor`  | 28.0–28.4 M/s         | up to 3.12 M/s            |
| ASP.NET Core                   | 27.5 M/s              | 2.55 M/s                  |
| hyper                          | 17.5 M/s              | 2.89 M/s                  |
| Vert.x                         | 14.3 M/s              | 2.89 M/s                  |
| Netty                          | 12.2 M/s              | 2.71 M/s                  |
| h2o                            | 9.50 M/s              | 2.92 M/s                  |
| Bun                            | 7.05 M/s              | 2.10 M/s                  |
| nginx                          | 4.85 M/s              | —                         |
| Go `net/http`                  | 1.61 M/s              | 0.39 M/s                  |
| Node.js                        | 1.46 M/s              | 1.15 M/s                  |
| fasthttp, one process per core | 14.6 M/s              | 2.55 M/s                  |
| fasthttp, one process          | 0.57 M/s              | 0.58 M/s                  |

The JSON column is the honest one: one request per round trip. The spread between h2o, hyper, Vert.x and ASP.NET Core shrinks from a factor of three to 15%. The two fasthttp rows are the same library on the same machine: starting one process per core instead of one process changes the result by a factor of 25. Go's `net/http` has only the slow form in this round, so its row does not say what the library can do.

### Known gaming

The rules forbade precomputing the whole response and required `Server` and `Date` ([test requirements][tfb-wiki]). Entries still pushed against them, and the project answered with labels: an entry declares its approach as `realistic` or `stripped`. The rankings show both by default. `mrhttp`, first in plaintext under "Python", is a C server. **A TechEmpower rank tells how far an entry was specialised, not what a user of that library gets.**

---

## HttpArena

[HttpArena][arena] is the suite people moved to. It is open, runs on one dedicated machine and publishes a result file per entry. TechEmpower did not name a successor.

### Method

| Aspect            | What it does                                                                                                                               |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| Machine           | [Threadripper PRO 3995WX][arena-hw], 64 cores; Linux 6.17; server and generator each pinned to half of the threads                         |
| Network           | [Loopback][arena-profiles] with an MTU of 1500, containers on the host network                                                             |
| Generators        | [`gcannon`, `wrk`, `zrk`, `h2load`][arena-gen], chosen per profile                                                                         |
| Duration, repeats | 5 s in most profiles, three runs, and [_"the best run is kept"_][arena-profiles]                                                           |
| Validity          | A run with [more than 0.1% of answers outside 2xx is rejected][arena-gen]                                                                  |
| Entry classes     | `flagship`, `emerging`, `experimental` frameworks, and separately ranked `engine` and `infrastructure` entries; each `standard` or `tuned` |
| Beyond speed      | Protocol-compliance scores and a [resilience suite][arena-resilience] of attacks                                                           |

The best profile for our purpose is [`latency-1m`][arena-1m]. It offers one million requests per second over 1,024 connections, corrects for coordinated omission, and reports CPU time from the container's cgroup counters:

> _"Every other profile drives a server until it stops and reports where that was. This one fixes the load and reports the bill."_

### Results by language

Peak is `baseline-4096` (HTTP/1.1, 4,096 connections, no pipelining). CPU is `latency-1m`. Only entries that delivered the rate have a meaningful CPU figure; the others carry the rate they reached.

| Language   | Entry                                  | Kernel interface | Peak, M requests/s | CPU per request           | p99 at 1 M/s |
| ---------- | -------------------------------------- | ---------------- | ------------------ | ------------------------- | ------------ |
| Zig        | [`zix`][ar-zix] (engine)               | `io_uring`       | **4.44**           | 18.9 µs                   | 153 µs       |
| C          | [`apex-tuned`][ar-apex] (engine)       | `epoll`          | 4.40               | 19.1 µs                   | 138 µs       |
| C#         | [`minima-sync`][ar-minima] (engine)    | `io_uring`       | 4.38               | 19.3 µs                   | 155 µs       |
| C++        | [`TopStack`][ar-topstack] (engine)     | `epoll`          | 4.33               | 18.4 µs                   | 155 µs       |
| Rust       | [`tokio`][ar-tokio] with a hand parser | `epoll`          | 4.19               | 18.7 µs                   | 166 µs       |
| Java       | [`cardigan`][ar-cardigan] (engine)     | `io_uring`       | 4.04               | 20.7 µs                   | 161 µs       |
| C          | [h2o][ar-h2o] (infrastructure)         | `epoll`          | 3.64               | not run                   |              |
| C          | [nginx][ar-nginx] (infrastructure)     | `epoll`          | 3.28               | not run                   |              |
| Go         | [`uio-http1`][ar-uio] (experimental)   | `io_uring`       | 3.22               | 24.4 µs                   | 397 µs       |
| Rust       | [hyper][ar-hyper] (engine)             | `epoll`          | 3.00               | **22.4 µs**               | 173 µs       |
| Java       | [Vert.x][ar-vertx] on Netty            | `epoll`          | 2.54               | 25.5 µs                   | 220 µs       |
| JavaScript | [Bun][ar-bun]                          | `epoll`          | 2.19               | 29.8 µs                   | 259 µs       |
| Go         | [fasthttp][ar-fasthttp]                | Go runtime       | 1.19               | 33.4 µs                   | 1,112 µs     |
| C#         | [Kestrel][ar-kestrel] (engine)         | `epoll`          | 1.11               | 37.0 µs                   | 4,986 µs     |
| JavaScript | [Node.js][ar-node]                     | libuv            | 0.89               | 62.7 µs, reached 0.94 M/s | overloaded   |
| Go         | [`net/http`][ar-go] (`go-stdlib`)      | Go runtime       | 0.51               | 65.1 µs, reached 0.46 M/s | overloaded   |
| D          | [vibe.d][ar-vibe]                      | libuv or `epoll` | 0.23               | 207 µs, reached 0.29 M/s  | overloaded   |

Other profiles, same data:

- **HTTP/2 over TLS** (`baseline-h2-1024`): `caph` (Rust) 17.5 M/s with only 15 of its 64 threads busy, h2o 15.6 M/s, Bun 9.0 M/s, hyper 5.2 M/s, nginx 3.3 M/s, Kestrel 1.8 M/s, Go 0.53 M/s with a 99th percentile of 4.6 s.
- **JSON over TLS, HTTP/1.1** (`json-tls-4096`): 24 of 218 entries end between 1.80 and 1.90 M/s, many with spare CPU. nginx 1.31 M/s, Bun and h2o 1.23 M/s, Node.js 0.59 M/s, Kestrel 0.58 M/s, Go 0.33 M/s.

### How far to trust it

**High** for the relative order of entries that are far apart, and for CPU per request. Lower in these respects:

- **The top is the machine.** Thirty-one entries in sixteen languages above 4.0 M/s in the baseline and 24 entries within 5% in the TLS profile are the ceiling of the generator or of loopback, not a ranking. `caph` leaving three quarters of its CPU idle shows the same for HTTP/2.
- **Best of three hides variance.** Differences under about 5% mean nothing.
- **Loopback removes the network card**, its interrupts and segmentation offload. CPU per request over a real card is not the same number.
- **Engine entries are not servers one would deploy.** A hand-written parser for one route sits at the top of the list. The gap between `tokio` with a hand parser (18.7 µs) and hyper on the same runtime (22.4 µs), 3.7 µs, is a fair estimate of **what a complete HTTP/1.1 implementation costs above the kernel**. It is the most useful number on this page.
- **Many entries are unknown.** Several leaders are weeks-old projects in new languages. We cite them for the ceiling, not as models.

The gap that matters for D: vibe.d uses about ten times the CPU of hyper per request in this suite, and it did not reach the offered rate. Its 99th percentile at peak is 125 ms. The entry is an [optimised build][ar-vibe-docker] with one listener per core, 64 threads sharing one process and one garbage collector. We did not investigate the cause. The [D landscape][d-landscape] covers its design.

---

## Other suites

**[the-benchmarker/web-frameworks][tbm]** covers several hundred frameworks. The harness runs [`zrk --closed`][tbm] with keep-alive for 15 seconds per route, against `GET /` and `POST /user`. The README names neither the hardware nor the publication date of the results. Trust: **medium** for order of magnitude, low for ranks.

**Conformance and security suites** are the more useful comparison for correctness and have [their own page][conformance].

---

## Numbers published by implementers

| Source                                | Claim                                                                                             | Method                                                                                                                  | Trust                                                                                              |
| ------------------------------------- | ------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| [Cloudflare Pingora][pingora]         | _"about 70% less CPU and 67% less memory compared to our old service with the same traffic load"_ | Production, before and after; one company's own configuration of nginx and Lua                                          | **Medium**: real traffic, no raw data. A statement about a replacement, not about nginx            |
| [Cloudflare Pingora][pingora]         | Median time to first byte 5 ms lower, 95th percentile 80 ms lower                                 | Production. _"This is not because we run code faster."_ The cause is connection reuse, 87.1% to 99.92% for one customer | **High** as evidence that pool policy beats code speed                                             |
| [h2o][h2o-bench]                      | HTTP/1 and HTTP/2 throughput above nginx                                                          | Two EC2 `c3.8xlarge`, 612-byte file, 250 connections; the page itself marks charts as old                               | **Low** today: a decade-old machine type and old versions                                          |
| [.NET 9][net9]                        | HTTP/1.1 **client** throughput 666,886 → 892,749 requests/s (+33.87%)                             | Lock contention in the connection pool removed with a concurrent stack                                                  | **Medium**: machine not described beyond "a high number of CPU cores", but a real before and after |
| [.NET 9][net9]                        | HTTP/3 client 23,069 → 288,664 requests/s with several connections                                | 10,000 parallel requests, 28 processors                                                                                 | Medium: shows one multiplexed connection as a bottleneck                                           |
| [Netty `io_uring` 0.0.1][netty-uring] | 267,371 against 80,820 echo messages/s                                                            | One thread, 500 clients, 128 bytes, localhost; the baseline is `NioEventLoopGroup`                                      | **Low**, and [often misquoted](#claims-that-do-not-hold)                                           |
| [Bun][bun]                            | Express over TLS: 51,788 requests/s against 28,971 for Node.js                                    | `wrk -t 5 -c 50 -d 5s`, median of 5; sources in the repository                                                          | **Medium**: measures Express as much as the server                                                 |
| [fasthttp][fasthttp]                  | Server _"up to 6 times faster than net/http"_, client _"up to 4 times"_                           | Go micro-benchmarks, partly with an in-memory connection                                                                | **Low** for HTTP over sockets                                                                      |

Two of these change the design more than any throughput table. Pingora's gain came from **sharing one pool between threads**; .NET's gain came from **removing the lock such a shared pool needs**. Both are pool design, covered in [client policy][client-policy].

---

## HTTP client benchmarks

Clients are measured rarely and badly. We found:

| Source                             | What it measures                                                                                                                         | Problem for our use                                                                                                       |
| ---------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| [undici README][undici-bench]      | 50 connections, pipelining 10: `undici.dispatch` 20,786 requests/s, `undici.request` 16,851, `fetch` 5,439, `node:http` keep-alive 9,343 | The server [waits 1 ms and answers with 64 KiB][undici-server]. Mostly body transfer and pipelining, not per-request cost |
| [curl 8][curl-fast]                | One connection, 50 parallel HTTP/2 streams of 100 MB over TLS: 1,040 MB/s in 7.86.0, 2,450 MB/s in 8.0                                   | Bulk throughput against Apache on the same host. Says nothing about small requests                                        |
| [curl scorecard][curl-scorecard]   | A maintained harness for downloads, uploads and requests, for `h1`, `h2` and `h3`                                                        | Compares curl with curl. The right tool if we ever compare against curl's own optimum                                     |
| [.NET 9 blog][net9]                | See above                                                                                                                                | Regression number, no other client                                                                                        |
| [fasthttp README][fasthttp-client] | Client against `net/http`, 23.6 µs against 54.6 µs per end-to-end request over TCP with ten connections                                  | Client and server run in the same process, so half of it is the server                                                    |
| [zig-http-benchmarks][zig-bench]   | Go, Rust, curl and Zig clients, sequential requests                                                                                      | Times the whole process including start-up; an open issue is titled "Non-fair comparison of HTTP clients"                 |

**No published source compares libcurl, hyper, Go, .NET and undici under one method, and none reports CPU per request.** That is why the [local measurements][measurements] put clients first. Their result in one line, for a 13-byte body: 4.1 µs of CPU per request for bare bytes on a ring, 5.4 for hyper-util, 8.2 for libcurl, 9.5 to 10.0 for Bun, Go and .NET, 12.8 for undici.

---

## How to measure

### Closed and open loops

A **closed-loop** generator sends the next request when the previous one is answered. An **open-loop** generator sends on a schedule. A closed loop slows down with the server, so it never observes the queue a stalled server would have built. This is [coordinated omission][co]. The wrk2 README explains the mechanism ([`README.md#L303-L309`][wrk2-co]):

> _"Since each connection will only begin to send a request after receiving a response, high latency responses result in the load generator coordinating with the server to avoid measurement during high latency periods."_

| Tool     | Loop                                                                       | Corrects latency for the schedule                                                                                                   |
| -------- | -------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `wrk`    | Closed                                                                     | No                                                                                                                                  |
| `wrk2`   | Constant rate                                                              | [Yes: from the time the request _should_ have been sent][wrk2-model]. Last commit in 2019, HTTP/1.1 only                            |
| `oha`    | Closed, or a rate with `-q`                                                | [Only with `--latency-correction`][oha-co]; without it _"the results look better than what clients sending at that rate would see"_ |
| `h2load` | Closed with `-n` or `-D`; [`--rps`][h2load-rps] sets a rate per connection | Not documented; we treat its latencies as uncorrected. HTTP/1.1, HTTP/2 and HTTP/3                                                  |
| `zrk`    | Constant rate or closed                                                    | [Yes][arena-1m]                                                                                                                     |

Both loops have a use. **Closed loop, saturated:** capacity and CPU per request; ignore its percentiles. **Open loop at 50–80% of capacity:** latency. A page that prints both throughput and percentiles from one closed-loop run has measured only the first.

### Rules for our own benchmarks

1. **Report CPU time per request** (user and system) before requests per second. It is independent of how many cores the test got, it is what a user pays, and it exposes busy polling.
2. **Fix the number of requests or the rate**, not the duration, when comparing CPU.
3. **Pin** the measured process to one core whose sibling thread is idle, and the peer to others. Check that the peer is not the limit: for a client test the client's core must be full.
4. **Warm up inside the process.** JIT runtimes need tens of thousands of requests; connection set-up must not be in the measured window.
5. **Interleave the candidates and repeat**, at least five rounds, and print the spread. On a shared machine use the median and the minimum.
6. **State what loopback hides**: no network card, no interrupt moderation, no segmentation offload in hardware, an MTU of 65,536 unless changed, and a mandatory copy that makes [zero-copy sends][kernel-zc] slower.
7. **Count system calls and packets.** They are deterministic and catch regressions that noise hides.
8. **Measure one-connection latency too.** A Nagle stall is invisible in a pipelined or a one-packet benchmark and obvious in this one.
9. **Look at the 99.9th percentile only from an open loop** with at least some tens of thousands of samples.

---

## Summary by ecosystem

Server figures are HttpArena's CPU per request at 1 M requests/s. Client figures are [ours][measurements]: HTTP/1.1, 64 connections, 13-byte body, one core. The two columns come from different machines and must not be compared with each other.

| Ecosystem  | Best general server                    | Server CPU                            | Best general client       | Client CPU         | Core technique                                                                         | Trust                                                                  |
| ---------- | -------------------------------------- | ------------------------------------- | ------------------------- | ------------------ | -------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| C          | [h2o][p-h2o], [nginx][p-nginx]         | not run; 3.6 M/s peak                 | [libcurl][p-curl] multi   | 8.2 µs             | Incremental parser on the receive buffer, gathered writes, readiness loop              | High for order, medium for values                                      |
| C++        | [Envoy][p-envoy], uWebSockets          | 28.5 µs (uWebSockets from JavaScript) | none dominant             | not measured       | Buffer slices without copies; one loop per thread                                      | Medium                                                                 |
| Rust       | [hyper][p-hyper]                       | 22.4 µs                               | [hyper-util][p-hyper]     | **5.4 µs**         | Flattened or queued write buffers, no per-header allocation, task per connection       | High                                                                   |
| Go         | [`net/http`][p-go]; fasthttp for speed | 65.1 µs; 33.4 µs                      | [`net/http`][p-go]        | 9.7 µs             | Goroutine per connection, two per client connection; fasthttp reuses all objects       | High                                                                   |
| .NET       | [Kestrel][p-dotnet]                    | 37.0 µs                               | [`HttpClient`][p-dotnet]  | 10.0 µs            | Pipelines with pooled memory; lock-free idle stack in the client                       | High                                                                   |
| Java       | [Netty][p-java], Vert.x                | 25.5 µs                               | [`java.net.http`][p-java] | 108 µs             | Pooled direct buffers and a handler pipeline; the JDK client hands off between threads | High for the server; low for the client, which we confined to one core |
| JavaScript | [Bun][p-js]; Node.js                   | 29.8 µs; 62.7 µs                      | [undici][p-js]            | 12.8 µs            | Native parser under a scripting API; undici's parser is WebAssembly                    | High                                                                   |
| D          | vibe.d                                 | 207 µs, overloaded                    | none measured             | 4.1 µs, bytes only | Fibers over an event loop                                                              | Medium for vibe.d: one entry, not investigated                         |

---

## Claims that do not hold

- **"Server X does N million requests per second"** from TechEmpower plaintext: sixteen requests per packet, and for the leaders the speed of the network card.
- **"`io_uring` is three times faster than `epoll` for networking", citing Netty.** The [announcement][netty-uring] compares with the Java NIO transport, and says itself that it is _"only a quick benchmark on localhost"_. Same-code HTTP comparisons show [a few per cent][kernel-uring].
- **"fasthttp is ten times faster than `net/http`."** The project's README says up to six, from micro-benchmarks. In HttpArena it uses half the CPU per request.
- **"Cloudflare showed nginx wastes 70% of its CPU."** The comparison was with a specific nginx and Lua service, and the latency gain was attributed to connection reuse.
- **"HTTP/2 multiplexing makes small requests cheaper", and its opposite.** Both occur. Against HTTP/1.1 over TLS, [our measurements][measurements] show HTTP/2 halving the CPU per request for hyper-util (6.4 to 3.1 µs) and .NET (15.6 to 7.7), and doubling it for undici (16.8 to 35.1). Two things decide: whether the client puts the frames of many streams into one write, which libcurl and Go do not, and how much the library itself does per stream, where undici loses.

---

## Not verified

- Round 23 request rates are our own division of the raw totals; the project's site may show slightly different values.
- HttpArena's saturation at 4.4 M/s is inferred from the clustering of results, not from generator statistics.
- We did not re-run any HttpArena entry.
- The dashboard of `web-frameworks-benchmark` could not be read without a browser.

---

## Sources

- TechEmpower: [round 23 announcement][tfb-blog], [results][tfb-r23], [sunset notice][tfb-sunset], [test requirements][tfb-wiki]
- HttpArena at `abf96858a917`: documentation under `site/content/docs/`, results under `site/data/results/`
- wrk2, oha, nghttp2 (`h2load`), undici and curl source trees at the commits linked above

<!-- References -->

[tfb-r23]: https://www.techempower.com/benchmarks/#section=data-r23
[tfb-blog]: https://www.techempower.com/blog/2025/03/17/framework-benchmarks-round-23/
[tfb-sunset]: https://github.com/TechEmpower/FrameworkBenchmarks/issues/10932
[tfb-16]: https://github.com/TechEmpower/FrameworkBenchmarks/blob/523534bb61450e3522d775a749ad060753e26e3a/toolset/test_types/plaintext/plaintext.py#L76-L77
[tfb-lua]: https://github.com/TechEmpower/FrameworkBenchmarks/blob/523534bb61450e3522d775a749ad060753e26e3a/toolset/wrk/pipeline.lua
[tfb-wiki]: https://github.com/TechEmpower/FrameworkBenchmarks/wiki/Project-Information-Framework-Tests-Overview
[arena]: https://github.com/MDA2AV/HttpArena/tree/abf96858a9175b92688c9521466f0ed1e55b30cd
[arena-hw]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/content/docs/hardware/_index.md
[arena-profiles]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/content/docs/test-profiles/_index.md
[arena-gen]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/content/docs/load-generators/_index.md
[arena-1m]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/content/docs/test-profiles/h1/latency-1m/implementation.md
[arena-resilience]: https://github.com/MDA2AV/HttpArena/tree/abf96858a9175b92688c9521466f0ed1e55b30cd/site/content/docs/test-profiles/resilience
[ar-zix]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/zix.json
[ar-apex]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/apex-tuned.json
[ar-minima]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/minima-sync.json
[ar-topstack]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/topstack.json
[ar-tokio]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/tokio.json
[ar-cardigan]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/cardigan.json
[ar-h2o]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/h2o.json
[ar-nginx]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/nginx.json
[ar-uio]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/uio-http1.json
[ar-hyper]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/hyper.json
[ar-vertx]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/vertx.json
[ar-bun]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/bun.json
[ar-fasthttp]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/go-fasthttp.json
[ar-kestrel]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/kestrel.json
[ar-node]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/node.json
[ar-go]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/go-stdlib.json
[ar-vibe]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/vibe.d.json
[ar-vibe-docker]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/frameworks/vibed/Dockerfile
[tbm]: https://github.com/the-benchmarker/web-frameworks
[envoy-faq]: https://www.envoyproxy.io/docs/envoy/latest/faq/performance/how_to_benchmark_envoy
[pingora]: https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/
[h2o-bench]: https://h2o.examp1e.net/benchmarks.html
[net9]: https://devblogs.microsoft.com/dotnet/dotnet-9-networking-improvements/
[netty-uring]: https://netty.io/news/2020/11/16/io_uring-0-0-1-Final.html
[bun]: https://bun.sh/
[fasthttp]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/README.md#L43-L45
[fasthttp-client]: https://github.com/valyala/fasthttp/blob/a3b67042422ef6aa306b5ec8e5778250beeacce0/README.md#L112-L145
[undici-bench]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/README.md#L22-L46
[undici-server]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/benchmarks/server.js#L12-L40
[curl-fast]: https://daniel.haxx.se/blog/2023/04/28/curl-8-is-faster/
[curl-scorecard]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/internals/SCORECARD.md
[zig-bench]: https://github.com/orhun/zig-http-benchmarks/issues/2
[wrk2-co]: https://github.com/giltene/wrk2/blob/44a94c17d8e6a0bac8559b53da76848e430cb7a7/README.md#L303-L309
[wrk2-model]: https://github.com/giltene/wrk2/blob/44a94c17d8e6a0bac8559b53da76848e430cb7a7/README.md#L324-L334
[oha-co]: https://github.com/hatoo/oha/blob/74a40037d7279306c93debafcde228d01f69c5b0/README.md#L270-L277
[h2load-rps]: https://github.com/nghttp2/nghttp2/blob/4d0725b62fd4c1b9d950340a5e469a8ffb44a671/src/h2load.cc#L2867-L2868
[measurements]: ./measurements/index.md
[d-landscape]: ./d-landscape.md
[conformance]: ./conformance-suites.md
[client-policy]: ./client-policy.md
[kernel-zc]: ./kernel-io.md#zero-copy
[kernel-uring]: ./kernel-io.md#epoll-against-io-uring-for-small-requests
[co]: ./concepts.md#coordinated-omission
[pipelining]: ./concepts.md#persistent-connections-and-pipelining
[p-h2o]: ./h2o.md
[p-nginx]: ./nginx.md
[p-curl]: ./curl.md
[p-envoy]: ./envoy.md
[p-hyper]: ./hyper.md
[p-go]: ./go.md
[p-dotnet]: ./dotnet.md
[p-java]: ./java.md
[p-js]: ./javascript.md
