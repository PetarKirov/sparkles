# Local Measurements

A small, repeatable matrix of HTTP clients and servers on one machine: what a request costs in CPU time, instructions and system calls, and what `sparkles` has to beat.

| Field     | Value                                                                                                                                                         |
| --------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Date      | December 30, 2026                                                                                                                                             |
| Machine   | AMD Ryzen 9 7940HX, 16 cores, 32 threads, two core complexes with 32 MiB of L3 each; 29 GiB of memory                                                         |
| Kernel    | Linux 6.18.26, `performance` governor, boost on, mitigations on, `CONFIG_IRQ_TIME_ACCOUNTING=y`, `HZ=1000`                                                    |
| Transport | Loopback, `cubic`, default TCP buffers                                                                                                                        |
| Repeats   | Clients seven rounds, servers five, counters median of three                                                                                                  |
| Host load | **Shared with other jobs.** Load average on 32 threads: 6.0 to 22.9 during the client rounds (median 10.1), 4.0 to 42.7 during the server rounds (median 6.1) |
| Harness   | [`run.d`](./run.d), [`clients/`](./clients/raw-epoll.d), [`servers/`](./servers/sparkles.d)                                                                   |

**Last reviewed:** December 30, 2026

---

## Overview

### What it solves

[No published source][benchmarks] compares HTTP clients of different ecosystems under one method. The client is the first part of the HTTP work, so this page fills that gap first and measures servers second.

### Results in short

- **The best general client costs 1.2 µs more than bare bytes.** Per small request on one core, hyper-util needs 5.4 µs, the same exchange with hard-coded bytes on `event-horizon` 4.2 µs. libcurl needs 8.3 µs, Go 9.8, .NET 10.1, undici 13.0.
- **HTTP/2 halves the cost or doubles it.** hyper-util drops from 6.4 to 3.1 µs, undici rises from 16.8 to 35.1 µs. Batching frames into one write removes the kernel's share; the library's own work per stream can cost more than that saves.
- **`sparkles:http` answers a request in 41 ms** because it writes head and body separately without `TCP_NODELAY`. One socket option raises its rate at 64 connections from 1,560 to 96,000 requests per second.
- **Fewer system calls are not less work.** `event-horizon` makes 0.05 system calls per request against 2.0 for `epoll`, but the kernel executes about as many instructions for either.

---

## Method

One process is measured. It is pinned to CPU 10. The peer runs on CPUs 12 to 15, four other cores of the same complex. The sibling thread of CPU 10 was left to the scheduler, so other jobs could use it at times.

**Client runs.** Every client sends a fixed number of requests with a fixed number in flight, in a closed loop, reads the whole body, and reports its own clock and `getrusage` for the part after the warm-up. 64 requests are in flight, or one. The peer is nginx with four workers for HTTP/1.1, and h2o for HTTP/2, where the client's single connection occupies one server thread. HTTP/1.1 clients open 64 connections and do not pipeline.

**Server runs.** Every server gets one core. `h2load` drives it from four threads with 64 HTTP/1.1 connections, or four HTTP/2 connections with sixteen streams each. CPU time comes from `/proc/<pid>/stat`, which counts in steps of 10 ms, 0.03 µs per request or less except at 1 MiB.

| Case                  | Client requests (after warm-up) | Server requests (after warm-up) |
| --------------------- | ------------------------------- | ------------------------------- |
| 13 B, 1 KiB           | 200,000 (150,000)               | 400,000 (200,000)               |
| 1 KiB over TLS        | 200,000 (150,000)               | 300,000 (150,000)               |
| 1 KiB, one connection | 60,000 (60,000)                 | not measured                    |
| 1 MiB                 | 4,000 (2,000)                   | 10,000 (2,000)                  |

`java.net.http` got a quarter of the client counts and `sparkles:http` without `TCP_NODELAY` a fortieth of the server counts. Candidates are interleaved and the order rotates each round. Tables give the median, with the minimum and maximum in brackets.

**Versions.** nginx 1.31.8, h2o 2.3.0-rolling-2026-10-27, h2load 1.70.0; libcurl 8.22.0 with OpenSSL 3.5.9 and nghttp2 1.70.0; hyper 1.13.1, hyper-util 0.1.23, h2 0.4.21, tokio 1.55.1, rustls 0.23.49 with `ring`; Go 1.26.10, fasthttp 1.85.0; .NET SDK 10.0.401; OpenJDK 25.0.4.1; Node.js 24.21.0, undici 8.14.1; Bun 1.4.2; LDC 1.43.0. The D programs use the `checked` build type.

### What the CPU column leaves out

With `CONFIG_IRQ_TIME_ACCOUNTING`, `getrusage` does not count softirq time. On loopback that is where the TCP stack of the _receiver_ runs, on the sender's core. A client therefore shows "busy 70%" while its core is full. The `task-clock` column under [system calls and instructions](#system-calls-and-instructions) includes that time and is the better absolute number; `getrusage` has the smaller spread and is better for ranking.

---

## Clients

Median CPU time per request in microseconds, user and system, from `getrusage`:

| Client            | h1, 13 B | h1, 1 KiB | h1, 1 KiB, one connection | h1, 1 MiB | h1 + TLS, 1 KiB | h2 + TLS, 1 KiB | Peak memory, h1 1 KiB |
| ----------------- | -------- | --------- | ------------------------- | --------- | --------------- | --------------- | --------------------- |
| raw `epoll`       | 5.7      | 5.8       | 6.4                       | 70        |                 |                 | 7 MiB                 |
| raw event-horizon | 4.1      | 4.2       | 8.0                       | 68        |                 |                 | 10 MiB                |
| **hyper-util**    | **5.4**  | **5.4**   | **9.9**                   | 105       | **6.4**         | **3.1**         | 7 MiB                 |
| libcurl multi     | 8.2      | 8.3       | 14.7                      | **102**   | 9.9             | 11.1            | 9 MiB                 |
| Bun `fetch`       | 9.5      | 9.7       | 28.7                      | 541       | 12.0            |                 | 28 MiB                |
| Go `net/http`     | 9.7      | 9.8       | 15.5                      | 169       | 10.6            | 8.9             | 14 MiB                |
| .NET `HttpClient` | 10.0     | 10.1      | 26.9                      | 201       | 15.6            | 7.7             | 57 MiB                |
| undici            | 12.8     | 13.0      | 22.8                      | 385       | 16.8            | 35.1            | 162 MiB               |
| `java.net.http`   | 108      | 120       | 97                        | 1,820     | 122             | 86              | 218 MiB               |

The two raw clients hold the request as a constant and find `Content-Length` once per connection. They are the floor of this machine, not HTTP clients. They speak cleartext only. The Bun client has no HTTP/2 in this setup.

### Detail: HTTP/1.1, 1 KiB, 64 connections

| Client            | Thousand requests/s | CPU µs per request  | User + system | p50 µs | p99 µs |
| ----------------- | ------------------- | ------------------- | ------------- | ------ | ------ |
| raw `epoll`       | 110 (107–155)       | 5.82 (3.26–5.90)    | 0.65 + 5.12   | 147    | 415    |
| raw event-horizon | 160 (156–162)       | 4.24 (4.05–4.27)    | 0.77 + 3.47   | 105    | 172    |
| hyper-util        | 132 (129–135)       | 5.41 (5.31–5.43)    | 2.03 + 3.35   | 431    | 613    |
| libcurl multi     | 85 (83–86)          | 8.27 (8.10–8.29)    | 3.83 + 4.42   | 762    | 779    |
| Bun `fetch`       | 84 (78–85)          | 9.69 (9.58–10.02)   | 4.28 + 5.37   | 747    | 1,027  |
| Go `net/http`     | 74 (70–74)          | 9.82 (9.77–10.53)   | 4.90 + 4.92   | 873    | 1,876  |
| .NET `HttpClient` | 73 (71–75)          | 10.05 (9.93–10.75)  | 5.29 + 4.82   | 831    | 3,130  |
| undici            | 65 (61–66)          | 13.00 (12.88–13.73) | 8.76 + 4.48   | 939    | 1,669  |
| `java.net.http`   | 8 (7–9)             | 120.0 (105.6–130.6) | 67.8 + 52.2   | 7,684  | 14,909 |

### Detail: one connection, 1 KiB

The latency of one exchange without queueing:

| Client            | p50 µs | p99 µs | CPU µs per request  |
| ----------------- | ------ | ------ | ------------------- |
| raw `epoll`       | 16     | 18     | 6.43 (6.42–6.49)    |
| raw event-horizon | 16     | 18     | 7.97 (7.95–8.07)    |
| hyper-util        | 19     | 22     | 9.91 (9.81–10.15)   |
| libcurl multi     | 23     | 26     | 14.65 (14.39–15.05) |
| Go `net/http`     | 23     | 30     | 15.47 (15.38–15.73) |
| .NET `HttpClient` | 27     | 30     | 26.91 (25.45–27.47) |
| undici            | 31     | 36     | 22.79 (22.13–23.91) |
| Bun `fetch`       | 34     | 41     | 28.67 (28.56–29.41) |
| `java.net.http`   | 75     | 126    | 96.7 (78.7–110.7)   |

### Detail: large bodies and TLS

| Client            | h1, 1 MiB: CPU µs   | h1, 1 MiB: GiB/s | h1 + TLS: CPU µs    | h2 + TLS: CPU µs    | h2 + TLS: thousand/s |
| ----------------- | ------------------- | ---------------- | ------------------- | ------------------- | -------------------- |
| raw `epoll`       | 70.5 (69.5–71.2)    | 7.8              |                     |                     |                      |
| raw event-horizon | 67.8 (67.1–69.7)    | 8.7              |                     |                     |                      |
| libcurl multi     | 102.3 (101.9–103.0) | 6.3              | 9.90 (9.76–10.10)   | 11.11 (11.06–11.48) | 76                   |
| hyper-util        | 104.8 (96.8–182.5)  | 7.5              | 6.36 (6.23–6.41)    | 3.05 (3.02–3.15)    | 243                  |
| Go `net/http`     | 169.2 (168.8–182.5) | 4.2              | 10.61 (10.59–10.80) | 8.85 (8.61–8.98)    | 89                   |
| .NET `HttpClient` | 201.5 (198.2–213.4) | 3.6              | 15.56 (9.96–16.50)  | 7.71 (7.65–8.06)    | 129                  |
| undici            | 385.3 (372.6–414.2) | 2.5              | 16.84 (16.60–18.62) | 35.14 (29.89–37.27) | 28                   |
| Bun `fetch`       | 540.9 (477.9–832.5) | 1.8              | 11.97 (11.80–12.39) |                     |                      |

### Reading them

- **The kernel is most of the cost for good clients**, and the library's share is what differs. hyper-util spends 2.0 µs in user space, libcurl 3.8, Go and .NET about 5, undici 8.8.
- **hyper's HTTP/2 result is the best on this page**, with TLS included. Sixty-four requests share a few writes and reads, so the kernel's part falls to 0.4 µs. libcurl and Go make a write per request on HTTP/2 as well, so Go saves 17% and libcurl gets 12% dearer. undici batches, but executes 278,000 user instructions per request on this path, twice its figure for HTTP/1.1 over TLS.
- **At one connection, wake-ups dominate.** Bun and Java hand the response to another thread (see the `futex` calls below), and .NET spins with `sched_yield`. All three pay for it in system time.
- **At 1 MiB, copies dominate.** libcurl copies out of a receive buffer into the caller's callback, hyper hands out its own buffers and holds up to 78 MiB of them. Go reads 8 KiB at a time.
- **`java.net.http` is not measured fairly.** It uses several threads for one exchange and we gave it one core. With four cores and the full request count it still needs 66 µs (65–70) per 1 KiB request at 51,000 requests/s, and 39 µs over HTTP/2. The other clients were not repeated with four cores.

---

## System calls and instructions

Difference between a run of 3 _n_ and one of _n_ requests, so that start-up and warm-up cancel. Counted with `perf stat` and `strace -f -c`. Instruction counts moved little between our runs, except for .NET over HTTP/1.1: it gave 52,000 to 58,000 user instructions in some runs and 95,000 to 97,000 in others, for nearly the same work; `task-clock` is a median of three and moves with the load of the host.

| Client            | Case            | task-clock µs | Instructions, user | Instructions, kernel | System calls | Which                                                               |
| ----------------- | --------------- | ------------- | ------------------ | -------------------- | ------------ | ------------------------------------------------------------------- |
| raw `epoll`       | h1, 13 B        | 7.9           | 708                | 24,614               | 2.01         | `read`, `write`                                                     |
| raw event-horizon | h1, 13 B        | 6.3           | 7,164              | 20,777               | **0.05**     | `io_uring_enter`                                                    |
| hyper-util        | h1, 13 B        | 9.8           | 25,673             | 22,833               | 2.04         | `writev`, `recvfrom`                                                |
| libcurl multi     | h1, 13 B        | 12.0          | 72,637             | 22,519               | 2.06         | `sendto`, `recvfrom`                                                |
| Bun `fetch`       | h1, 13 B        | 10.2          | 36,219             | 24,440               | 12.5         | `getsockopt` 3.0, `write` 3.0, `futex` 2.5, `epoll_pwait2` 1.0 …    |
| Go `net/http`     | h1, 13 B        | 13.3          | 63,277             | 26,249               | 3.03         | `read` twice: the second returns `EAGAIN`                           |
| .NET `HttpClient` | h1, 13 B        | 15.6          | 52,197             | 22,136               | 3.62         | `recvfrom` twice, `epoll_wait` 0.5                                  |
| undici            | h1, 13 B        | 15.2          | 106,646            | 20,613               | 2.07         | `write`, `read`                                                     |
| `java.net.http`   | h1, 13 B        | 112           | 285,629            | 168,241              | 22.2         | `futex` 17.9                                                        |
| raw `epoll`       | one connection  | 10.6          | 630                | 32,510               | 3.00         | `epoll_wait`, `read`, `write`                                       |
| raw event-horizon | one connection  | 12.2          | 8,651              | 34,196               | **2.00**     | `io_uring_enter`: one for the send, one for the receive             |
| hyper-util        | one connection  | 14.3          | 27,218             | 33,483               | 4.00         | `epoll_wait` twice, `writev`, `recvfrom`                            |
| libcurl multi     | one connection  | 20.1          | 69,116             | 37,112               | 4.00         | `poll`, `sendto`, `recvfrom`, `read`                                |
| raw `epoll`       | h1, 1 MiB       | 121           | 1,875              | 461,460              | 18.1         | `read` of 64 KiB                                                    |
| raw event-horizon | h1, 1 MiB       | 119           | 47,652             | 445,611              | **0.29**     | `io_uring_enter`                                                    |
| hyper-util        | h1, 1 MiB       | 114           | 92,405             | 262,074              | 4.12         | `recvfrom` 3.0, into a buffer that grows                            |
| libcurl multi     | h1, 1 MiB       | 159           | 145,216            | 559,180              | 66.3         | `recvfrom` of 16 KiB                                                |
| Go `net/http`     | h1, 1 MiB       | 249           | 176,965            | 831,801              | 132          | `read` of 8 KiB                                                     |
| hyper-util        | h1 + TLS, 1 KiB | 8.7           | 29,430             | 20,321               | 2.04         | `writev`, `recvfrom`                                                |
| libcurl multi     | h1 + TLS, 1 KiB | 14.5          | 87,020             | 22,449               | 2.06         | `sendto`, `recvfrom`                                                |
| .NET `HttpClient` | h1 + TLS, 1 KiB | 12.6          | 57,592             | 24,921               | 3.81         | `recvfrom` twice; an earlier run: 22.4 µs, 96,546 user instructions |
| Go `net/http`     | h1 + TLS, 1 KiB | 12.7          | 68,770             | 25,559               | 3.03         | `read` twice, `write`                                               |
| Bun `fetch`       | h1 + TLS, 1 KiB | 16.2          | 65,630             | 30,067               | 12.8         | as without TLS                                                      |
| undici            | h1 + TLS, 1 KiB | 21.2          | 133,832            | 23,912               | 2.05         | `write`, `read`                                                     |
| `java.net.http`   | h1 + TLS, 1 KiB | 102           | 300,950            | 92,594               | 10.8         | `futex` 7.6                                                         |
| hyper-util        | h2 + TLS, 1 KiB | **3.3**       | 31,351             | **1,374**            | 0.22         | `recvfrom` 0.14, `writev` 0.03                                      |
| .NET `HttpClient` | h2 + TLS, 1 KiB | 8.1           | 56,740             | 3,519                | 0.20         | `recvfrom` 0.13                                                     |
| Go `net/http`     | h2 + TLS, 1 KiB | 11.9          | 71,842             | 22,324               | 1.59         | `write` 1.25                                                        |
| libcurl multi     | h2 + TLS, 1 KiB | 13.7          | 108,671            | 17,201               | 1.11         | `sendto` 1.00                                                       |
| undici            | h2 + TLS, 1 KiB | 32.8          | 278,378            | 1,703                | 0.24         | mostly user space                                                   |
| `java.net.http`   | h2 + TLS, 1 KiB | 53.0          | 248,053            | 75,071               | 5.11         | `futex` 3.3, `writev` 1.0                                           |

Three observations for the design:

1. **The ring removes 98% of the system calls and hardly any instructions.** With 64 connections the two raw clients differ by 40 times in system calls. Their kernel instructions differ by 16%, in favour of the ring at 13 bytes and of `epoll` at 1 KiB (17,797 against 20,851). The TCP stack, not the kernel entry, is the cost.
2. **The fiber loop has a user-space cost of about 6,500 instructions per request** for one send and one receive. That is a quarter of everything hyper-util executes in user space for a full HTTP exchange. It is worth a profile before the HTTP client is built on it.
3. **With one connection the loop enters the kernel twice per exchange.** The send completes inline, the fiber resumes, and the receive is submitted by a second call. Submitting both together would save one of the two ([kernel I/O][kernel-link]).

---

## Servers

One core per server, driven by `h2load`. CPU time per request in microseconds, median and range of five rounds:

| Server                      | h1, 13 B             | h1, 1 KiB            | h1, 1 MiB           | h1 + TLS, 1 KiB      | h2 + TLS, 1 KiB      | Peak memory |
| --------------------------- | -------------------- | -------------------- | ------------------- | -------------------- | -------------------- | ----------- |
| hyper                       | **4.33** (4.20–5.17) | **4.47** (4.38–5.22) | 111 (109–117)       | **5.67** (5.30–6.60) | 5.07 (5.03–5.43)     | 6 MiB       |
| nginx                       | 5.15 (4.38–5.28)     | 5.17 (4.88–5.38)     | **66** (61–83)      | 7.40 (6.97–7.57)     | 5.27 (5.20–5.47)     | 11 MiB      |
| fasthttp                    | 5.15 (4.75–5.35)     | 5.17 (4.97–5.35)     | 196 (182–214)       | 7.13 (5.93–7.60)     | not supported        | 92 MiB      |
| Bun                         | 5.25 (5.22–5.65)     | 5.33 (5.22–5.88)     | 150 (145–157)       | 7.17 (6.33–7.53)     | not run              | 28 MiB      |
| h2o                         | 7.03 (6.95–7.47)     | 7.30 (6.92–7.67)     | 99 (75–106)         | 6.43 (5.70–8.93)     | **1.60** (1.57–1.60) | 11 MiB      |
| Go `net/http`               | 7.50 (7.30–8.60)     | 7.67 (7.38–8.80)     | 119 (117–121)       | 8.37 (8.23–8.83)     | 19.47 (18.27–19.70)  | 14 MiB      |
| Kestrel                     | 8.50 (8.45–8.55)     | 5.62 (5.50–6.03)     | 285 (279–316)       | 9.57 (9.40–9.80)     | 5.67 (5.30–5.87)     | 156 MiB     |
| Node.js                     | 9.75 (9.35–10.25)    | 9.75 (9.43–10.35)    | 123 (119–138)       | 14.70 (13.83–17.00)  | 18.77 (16.77–21.33)  | 148 MiB     |
| `sparkles:http`             | 9.00 (8.00–9.00)     | 10.00 (9.00–11.00)   | 2,120 (2,000–2,840) | no TLS               | no HTTP/2            | 10 MiB      |
| the same, `TCP_NODELAY` set | 6.58 (6.30–6.80)     | 9.25 (8.95–10.72)    | 4,989 (4,835–7,071) | no TLS               | no HTTP/2            | 10 MiB      |

Throughput in thousand requests per second, median:

| Server                      | h1, 13 B | h1, 1 KiB | h1, 1 MiB | h1 + TLS, 1 KiB | h2 + TLS, 1 KiB |
| --------------------------- | -------- | --------- | --------- | --------------- | --------------- |
| hyper                       | 132      | 129       | 6         | 109             | 137             |
| nginx                       | 129      | 128       | 6         | 98              | 125             |
| fasthttp                    | 125      | 120       | 4         | 101             |                 |
| Bun                         | 134      | 136       | 5         | 104             |                 |
| h2o                         | 89       | 80        | 6         | 104             | **525**         |
| Go `net/http`               | 95       | 92        | 6         | 92              | 39              |
| Kestrel                     | 91       | 125       | 3         | 84              | 160             |
| Node.js                     | 70       | 70        | 6         | 52              | 51              |
| `sparkles:http`             | 1.6      | 1.6       | 0.3       |                 |                 |
| the same, `TCP_NODELAY` set | 96       | 56        | 0.1       |                 |                 |

Notes:

- **The servers do not all do the same work.** nginx answers the small bodies from its configuration and `sendfile`s the large one. h2o opens and reads a file on `tmpfs` for each request, which explains its HTTP/1.1 rows. The others answer from memory. nginx's large-body advantage is `sendfile`.
- **Kestrel's 13-byte row** is dearer than its 1 KiB row. We did not find out why.
- **h2o's HTTP/2 result** shows what batching is worth: sixteen streams per connection share one read and one write.
- **`sparkles:http` copies bodies in 512-byte pieces**, one `send` each. A 1 KiB body takes two sends and costs 2.7 µs more than 13 bytes. A 1 MiB body takes 2,048 sends and 2 to 5 ms of CPU, against 66 to 285 µs elsewhere.

---

## Two writes without `TCP_NODELAY`

[`plaintext-server.d`][plaintext] is the existing demonstration server of `sparkles:http`. We ran it as it is and with `TCP_NODELAY` set on the listener, the only difference:

| 64 connections, 13 B   | As it is            | `TCP_NODELAY`          |
| ---------------------- | ------------------- | ---------------------- |
| Requests/s, one core   | 1,555 (1,497–1,558) | 96,000 (94,000–97,000) |
| Per connection         | 24 requests/s       | 1,500 requests/s       |
| Median latency         | **41.0 ms**         | 0.19 ms                |
| 99th percentile        | 42.4 ms             | 5.5 ms                 |
| CPU used by the server | 1% of the core      | 64%                    |

The server is idle. `writeResponse` issues one `send` for the head and one for the body. Nagle's algorithm holds the second segment until the first is acknowledged, and the client's kernel delays that acknowledgement by [at least 40 ms][delack]. The kernel page explains the [rule][kernel-nagle].

The option is necessary and not sufficient. It leaves two packets and two operations per response, and with 512-byte pieces it makes a 1 MiB body **more** expensive, 5.0 ms of CPU instead of 2.1, because every piece becomes a packet. The fix is one gathered write of head and body, with the option set as well for streamed bodies.

---

## Noise, and one discarded run

The host was in use by other jobs. The fixed-request design makes CPU per request fairly robust; throughput is less so. Of the 49 client rows, 31 have a spread (maximum minus minimum) under 10% of the median, and 17 under 5%. Rows to treat with care: raw `epoll` at 64 connections has two modes, about 3.3 and 5.8 µs, .NET over TLS two, about 10 and 15.6 µs. These rows, raw `epoll` in its other two cases, and hyper-util and Bun at 1 MiB were measured again for five rounds under a lighter load (load average 2.2 to 6.8). All medians stayed within 7% (raw `epoll` 5.4, 5.8 and 6.5 µs, .NET 15.8, hyper-util at 1 MiB 105) and the two modes returned, so the load of the host does not explain them. We did not find the cause. Do not rank by differences under 10%.

**An earlier client run is discarded.** In it nginx served the 1 KiB body as a file on ZFS. The same file came back at 45,000 or at 137,000 requests per second from run to run, and every client looked alike because all of them waited for the server. HTTP/2 went through a single nginx worker and was capped near 45,000 requests per second for every client. Bodies are now in memory or on `tmpfs`, and HTTP/2 goes to h2o. Client CPU per request in that run was up to 100% higher for the same work, because a client that gets one response per wake-up cannot batch. **The peer must be faster than the subject even when only CPU per request is of interest.**

Two partial server runs, one stopped by us and one ended by a defect in the runner, are discarded as well. The server table comes from one complete later run. The counters for HTTP/1.1 without TLS and those with TLS come from two separate runs, because the first was cut off by a restart.

---

## What the numbers support

Supported:

- The order of clients by CPU per request on one core, for small responses on warm connections.
- The size of the Nagle stall, the count of system calls, the count of instructions.
- That HTTP/2 can be either cheaper or dearer per request than HTTP/1.1.

Not supported:

- Behaviour over a network. Loopback has no card, no interrupts and no loss, and always copies.
- Tail latency. The loops are closed, so percentiles show queueing under full load, not service quality ([coordinated omission][co]).
- Scaling over cores. Every subject had one. This hides lock contention in client pools, which [mattered for .NET][benchmarks], and penalises runtimes with helper threads.
- Connection set-up, TLS handshakes, name resolution, redirects, compression, uploads: not exercised.
- TLS implementations against each other. Certificate checks were off and each client negotiated its own preferred cipher.

---

## Suggested targets for `sparkles`

Relative targets survive a change of machine; absolute ones hold for this one.

| Quantity                                               | Now                       | Target                                        | Reference            |
| ------------------------------------------------------ | ------------------------- | --------------------------------------------- | -------------------- |
| Client, h1, 1 KiB, 64 in flight: CPU per request       | raw floor 4.2 µs          | at most 6 µs, and within 1.2 times hyper-util | hyper-util 5.4       |
| Client, h1, one connection: median latency             | raw floor 16 µs           | at most 20 µs                                 | hyper-util 19        |
| Client, h1, one connection: kernel entries             | 2                         | 1                                             | raw `epoll` 3        |
| Client, h1, 1 MiB: CPU per request                     | raw floor 68 µs           | at most 100 µs                                | libcurl 102          |
| Client, h2 + TLS, 1 KiB, 64 in flight: CPU per request | none                      | at most 5 µs, and less than over HTTP/1.1     | hyper-util 3.1       |
| Client: user instructions per small request            | loop alone 7,200          | at most 25,000 in total                       | hyper-util 25,700    |
| Server, h1, 13 B: median latency at 64 connections     | 41 ms                     | no timer involved                             | every other server   |
| Server, h1, 13 B: CPU per request                      | 6.6 µs with `TCP_NODELAY` | at most 5.5 µs                                | hyper 4.3, nginx 5.2 |
| Server, h1, 1 MiB: CPU per request                     | 2,100 µs                  | at most 120 µs                                | hyper 111, Go 119    |

Count system calls and instructions in continuous integration, since they do not depend on load. Keep times for a quiet machine.

---

## Reproduce

[`run.d`](./run.d) builds, runs and stops everything. It refuses to start when its ports are taken and fails on any request that does not return the expected body.

```bash
# in this directory, inside the repository's development shell, with these on PATH:
# nginxMainline h2o bun go dotnet-sdk_10 openjdk25 (nixpkgs b32e1eb268f8a32ec738297d6a0cc0374c184fa8)
./run.d build "$WORK"          # compiles into $WORK
./run.d clients "$WORK" 7      # tables on standard output, samples in $WORK/clients.jsonl
./run.d servers "$WORK" 5
./run.d counters "$WORK"
```

The CPU numbers are constants at the top of the file. Pick a core and four neighbours that share its last-level cache.

| Subject         | Source                                                                                                                                                                                                                                                                                                           |
| --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Raw clients     | [`raw-epoll.d`](./clients/raw-epoll.d), [`raw-horizon.d`](./clients/raw-horizon.d)                                                                                                                                                                                                                               |
| Library clients | [`curl-multi.c`](./clients/curl-multi.c), [`client.rs`](./clients/hyper/src/bin/client.rs), [`main.go`](./clients/go/main.go), [`Program.cs`](./clients/dotnet/Program.cs), [`Client.java`](./clients/java/Client.java), [`client.mjs`](./clients/node/client.mjs)                                               |
| Servers         | [`nginx.conf`](./servers/nginx.conf), [`h2o.conf`](./servers/h2o.conf), [`server.rs`](./clients/hyper/src/bin/server.rs), [`main.go`](./servers/go/main.go), [`Program.cs`](./servers/dotnet/Program.cs), [`node.mjs`](./servers/node.mjs), [`bun.mjs`](./servers/bun.mjs), [`sparkles.d`](./servers/sparkles.d) |

---

## Sources

- The harness in this directory; raw samples were not kept in the repository
- Linux v6.18, [`include/net/tcp.h`][delack] for the delayed-acknowledgement bounds
- [Published benchmarks][benchmarks] · [Kernel I/O][kernel-io] · [`event-horizon` benchmarks][eh-bench]

<!-- References -->

[benchmarks]: ../benchmarks.md
[kernel-io]: ../kernel-io.md
[kernel-link]: ../kernel-io.md#reducing-the-fixed-cost-of-an-operation
[co]: ../concepts.md#coordinated-omission
[eh-bench]: ../../../specs/event-horizon/benchmarks.md
[plaintext]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/examples/plaintext-server.d
[kernel-nagle]: ../kernel-io.md#nagle-s-algorithm-meets-the-delayed-acknowledgement
[delack]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/net/tcp.h#L151-L156
