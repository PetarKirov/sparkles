# QUIC implementations

Nine QUIC stacks compared by what decides whether one can live under a completion loop: who does the I/O, who owns time and buffers, what is remembered for retransmission, and what it all costs.

| Field           | Value                                                                                                                                                                                                               |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Question        | Which design to copy for `sparkles:http`, and whether to bind a library or write the engine in D                                                                                                                    |
| Libraries read  | [quiche][quiche] 0.30.2, [ngtcp2][ngtcp2] 1.28.0-DEV, [quinn-proto][quinn] 0.12.0, [s2n-quic][s2n] 1.94.0, [msquic][msquic] 2.7.0, [quic-go][quicgo], [lsquic][lsquic] 4.14, [quicly][quicly], OpenSSL [3.5.9][o35] |
| Revisions       | December 2026, by commit in every link                                                                                                                                                                              |
| Method          | Source reading, counting, and published measurements. One of them was run: OpenSSL's stack, as the other end of [`openssl-interop.d`][x-io]                                                                         |
| Companion pages | [QUIC transport](./quic.md), [sans-I/O cores](./sans-io.md), [nghttp2](./nghttp2.md), [TLS](./tls.md), [benchmarks](./benchmarks.md)                                                                                |

**Last reviewed:** December 31, 2026

---

## Overview

### The answer in short

1. **Two fit without a fight: ngtcp2 and quinn-proto.** Both take time as an argument, write into the caller's buffer and never touch a socket. Only ngtcp2 can be called from D without a shim in another language.
2. **OpenSSL's own QUIC stack is not a candidate.** It wants a socket-like `BIO`, calls the network itself, and allocates per packet. curl [removed it][curl-drop] in January 2026. Use OpenSSL for TLS and packet protection, not for transport.
3. **Eight of the nine retransmit by range and control frame, one by packet.** Copy the eight.
4. **A whole stack costs about 2 µs of one core per packet at full speed,** ten times the cost of encryption. System calls and per-packet bookkeeping are the bill.
5. **Nobody's transport is small.** The smallest complete ones are 12,700 to 28,300 lines of code, plus tests of the same order.

### The design question

QUIC runs over UDP, usually in user space, so every library must decide where it ends. quinn-proto states the narrow answer ([`lib.rs`][q-lib]):

> _"It contains no networking code and does not get any relevant timestamps from the operating system."_

msquic states the wide one ([`Execution.md`][ms-exec]):

> _"MsQuic creates its own threads by default to manage the execution of its logic."_

---

## Size

Lines that are neither blank nor comments, headers included, tests and generated tables of tests excluded, counted with one script at the linked revisions.

| Library       | Language | Counted                               | Files | Code lines | Largest file, raw lines           |
| ------------- | -------- | ------------------------------------- | ----- | ---------- | --------------------------------- |
| quicly        | C        | `lib`, `include`                      | 34    | 12,685     | —                                 |
| quinn-proto   | Rust     | `src`                                 | 49    | 15,923     | `connection/mod.rs`, 4,488        |
| quiche        | Rust     | `src` without `h3`                    | 50    | 21,771     | `lib.rs`, 9,919                   |
| OpenSSL 3.5.9 | C        | `ssl/quic`                            | 49    | 24,323     | `quic_impl.c`, 5,479              |
| quic-go       | Go       | without `http3`                       | 156   | 24,341     | —                                 |
| ngtcp2        | C        | `lib`                                 | 98    | 28,286     | `ngtcp2_conn.c`, 15,096           |
|               |          | TLS glue for OpenSSL                  |       | + 2,573    |                                   |
| msquic        | C        | `src/core`                            | 84    | 45,777     | `connection.c`, 8,345             |
|               |          | `src/platform`: sockets, TLS, threads |       | + 35,546   |                                   |
| lsquic        | C        | all, with HTTP/3 and Google QUIC      | 176   | 71,644     | `lsquic_full_conn_ietf.c`, 13,122 |
| s2n-quic      | Rust     | transport crate                       |       | 23,391     | —                                 |
|               |          | core and crypto crates                |       | + 56,761   |                                   |

About 18,300 of lsquic's lines are HTTP or Google QUIC. The numbers do not compare like with like: quinn-proto leaves sockets to another crate, and s2n-quic's core crate contains much that others keep out of the transport. ngtcp2's tests are 29,726 lines and quiche's main test file is 11,032.

One pattern repeats: the connection file is the largest everywhere, by far. Parsing, ranges, congestion control and connection IDs are separable. Packet assembly and frame dispatch are not, and they grow.

---

## Who does the I/O and who owns time

| Library     | Sans-I/O | Datagram in                                                      | Datagram out                                             | Clock                                                                                          |
| ----------- | -------- | ---------------------------------------------------------------- | -------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| ngtcp2      | yes      | [`read_pkt`][ng-read] with the time                              | written into the caller's buffer, with the time          | argument; next deadline by [`get_expiry2`][ng-expiry]                                          |
| quinn-proto | yes      | [`handle_event`][q-event], time inside the event                 | [`poll_transmit(now, max, buf)`][q-transmit]             | argument; [`poll_timeout`][q-timeout]                                                          |
| quiche      | nearly   | [`recv(&mut buf)`][qc-recv], opened in place                     | [`send(&mut out)`][qc-send]                              | [reads it itself][qc-timeout]; `timeout()` returns a duration                                  |
| quicly      | nearly   | `quicly_receive`                                                 | [`quicly_send`][ql-send], many datagrams into one buffer | [a callback][ql-now] in the context                                                            |
| s2n-quic    | in part  | [a queue trait][s2n-endpoint], implemented by its platform crate | the same                                                 | [a trait][s2n-clock] passed to each call                                                       |
| lsquic      | in part  | [`packet_in`][lsq-in]                                            | [a callback][lsq-out] with a batch of packets            | reads it itself; [earliest tick][lsq-tick] for all connections                                 |
| quic-go     | no       | a goroutine per socket                                           | the connection's goroutine                               | [a timer per connection][go-timer]                                                             |
| msquic      | no       | its own datapath: epoll, io_uring, kqueue, IOCP, XDP             | its own                                                  | [a timer wheel per worker][ms-worker]                                                          |
| OpenSSL     | no       | [a reactor][o-reactor] that calls `BIO_recvmmsg`                 | `BIO_sendmmsg`, inside application calls                 | replaceable callback; the application [must keep calling][o-assist], or accept a helper thread |

What matters for a completion loop:

- **Time as an argument** is what makes `TestClock` work. "Nearly" costs exactly that: quiche's `on_timeout()` calls `Instant::now()`, so a simulated hour takes an hour, or a patch.
- **Writing into the caller's buffer** is what lets the kernel own a send. ngtcp2, quinn-proto, quiche and quicly all do; quicly and quinn-proto fill several equal datagrams for segmentation offload in one call.
- **msquic's loop can be driven from outside,** through [custom execution contexts][ms-custom], but it is still msquic's loop, over epoll, kqueue or IOCP. Two loops that each want to block are a poor match for one `sparkles:event-horizon` loop per thread.
- **OpenSSL's reactor exports descriptors and a timeout** for the application to wait on. That is readiness, not completion. The experiment ran it over a datagram pair in memory, which works and costs a copy each way.

---

## Buffers, records and retransmission

| Library     | Remembered per packet                                                 | On loss                                                              | Stream bytes until acknowledged                                              |
| ----------- | --------------------------------------------------------------------- | -------------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| ngtcp2      | [entry][ng-rtb] with a [chain of frames][ng-frc]                      | frames return to the stream or the queue                             | **with the application**, which [must keep them][ng-keep]                    |
| quinn-proto | [`SentPacket`][q-sent]: control retransmits in a box, stream ranges   | ranges return to [`SendBuffer`][q-buf]; control values are rewritten | reference-counted `Bytes` in the stream                                      |
| quiche      | [`Sent`][qc-sent] with a small vector of frames                       | frames are handled one by one                                        | reference-counted buffers in the stream                                      |
| s2n-quic    | [size, time, path][s2n-sent]; no frames                               | each component looks up [its own ranges][s2n-tx] by packet number    | `Bytes` in the stream                                                        |
| quicly      | [a compact map][ql-sentmap] of 32-octet entries, each with a callback | the callback decides                                                 | with the application, through stream callbacks                               |
| msquic      | [metadata][ms-sent] with a tail of frame records                      | [a switch over frame types][ms-retx]                                 | copied inside by default, or [held in the application's buffers][ms-streams] |
| quic-go     | [stream frames and control frames][go-packet], each with a handler    | the handler [queues the frame][go-lost]                              | copied into pooled frames                                                    |
| lsquic      | [the packet itself][lsq-po], payload included, with frame records     | [the packet moves to a lost queue][lsq-lost] and gets a new number   | in the packet                                                                |
| OpenSSL     | chunks and control items                                              | [ranges marked lost, control frames regenerated][o-lost]             | a ring buffer in the stream                                                  |

**By packet or by range.** lsquic keeps the plaintext packet and sends it again under a new number. That makes loss cheap: nothing is assembled again. The price is in the other cases. When the maximum size shrinks, packets must be split; when a stream is reset, its frames must be cut out of packets already built; and a stale `MAX_DATA` goes out as it was. The other libraries keep small facts and build a fresh packet. [RFC 9000 §13.3][r9000-13.3] allows both and prefers the second.

**Three ways to store the facts** deserve comparison:

1. a fixed record with a short inline list (msquic, quiche): simple, but the worst case sets the size, or the list allocates;
2. one flat log where a packet header is followed by its frames (quicly): no allocation per packet, no waste, and it is discarded from the front;
3. nothing central, every component remembers (s2n-quic): elegant, but each component needs its own bounded map.

The second suits D best. It is a ring of fixed 32-octet entries, and its bound is one number.

**Receive side.** s2n-quic copies stream data into [regions of 4 KiB and up][s2n-reasm] at fixed offsets, with a cap of 4,096 slots for gaps. msquic has a [doubling ring][ms-recv] and warns: "We must always be willing/able to allocate the buffer length advertised to the peer". quinn-proto and OpenSSL's stack kept references to the received packet, and both had to publish an advisory for memory pinned by tiny fragments ([quinn][a-quinn-pin], [OpenSSL][o-changes]).

## Allocation

| Library     | Strategy                                                                                                 | Steady state per packet, by reading            |
| ----------- | -------------------------------------------------------------------------------------------------------- | ---------------------------------------------- |
| ngtcp2      | [allocator hook][ng-mem] per connection; [free lists][ng-pool] for records, frames and streams           | none once the lists are warm, reordering aside |
| quicly      | sent map in blocks                                                                                       | none on most packets                           |
| lsquic      | [object pools][lsq-malo] per engine, buffers from the application if it supplies [an interface][lsq-mem] | none once warm                                 |
| msquic      | [pools per partition][ms-pools]                                                                          | none once warm                                 |
| quic-go     | [`sync.Pool`][go-pool]; the garbage collector for the rest                                               | some                                           |
| quinn-proto | global allocator; `Bytes` with counted references                                                        | some                                           |
| quiche      | global allocator; `Vec` per range                                                                        | some                                           |
| s2n-quic    | global allocator; ring buffers for datagrams                                                             | some                                           |
| OpenSSL     | `OPENSSL_malloc` for [records in][o-rxe] and [out][o-txe], with lists for reuse                          | control frames and growth                      |

None of this was measured here. The KIT study found the [same library 34% faster][kit] under a leaner traffic generator (3.6 against 4.81 Gbit/s for lsquic) and named more frequent `malloc` calls as a likely cause.

## Limits they chose

| Limit                             | quiche              | ngtcp2              | quinn-proto        | quic-go        | msquic          | s2n-quic     |
| --------------------------------- | ------------------- | ------------------- | ------------------ | -------------- | --------------- | ------------ |
| Packets kept before keys arrive   | [10][qc-const]      | [4][ng-const]       | —                  | [32][go-const] | [15][ms-const]  | —            |
| `CRYPTO` reassembly               | 64 KiB              | 64 KiB              | [16 KiB][q-config] | 16 KiB         | 32 KiB          | —            |
| Received ranges                   | 68                  | 32                  | —                  | 64             | by memory       | —            |
| Active connection IDs             | —                   | [8 unused][ng-dcid] | —                  | 4              | 4               | [3][s2n-cid] |
| `PATH_CHALLENGE` queue            | 3                   | —                   | —                  | —              | —               | —            |
| Sent packets tracked              | 22,000              | —                   | —                  | 25,000         | —               | —            |
| Stream / connection window, start | caller's / caller's | caller's            | 1.25 MB / none     | 512 / 768 KiB  | 64 KiB / 16 MiB | —            |

A dash means that the value was not looked up, not that there is no limit. Every library that has them uses three packets and 333 ms, as RFC 9002 recommends.

**Congestion control:** ngtcp2, quiche, quinn-proto, s2n-quic, msquic and lsquic have CUBIC and a version of BBR. quic-go at this revision has [Reno][go-reno], with an experimental low-latency mode. OpenSSL's stack has [NewReno only][o-cc].

---

## CPU cost, from published sources

Nobody publishes cycles per packet directly. The last column is **derived here** from the published throughput, assuming that the sender's core was saturated, which each source states.

| Source and conditions                                                                                                         | Stack                                     | Published                                           | Derived                         |
| ----------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------- | --------------------------------------------------- | ------------------------------- |
| [Fastly, 2020][fastly]: Core m3-6Y30 fixed at **400 MHz**, one core, Linux 5.3, AES-128-GCM, 1 Gbit/s USB adapter, no loss    | TLS 1.3 over TCP, no segmentation offload | 466 Mbit/s                                          | 7.4 × 10⁹ cycles/GiB            |
| the same                                                                                                                      | quicly as it was, 1,280-octet packets     | 196 Mbit/s                                          | 17.5 × 10⁹, 21,000 per packet   |
| the same, one `ACK` per ten packets                                                                                           | quicly                                    | 240 Mbit/s                                          | 14.3 × 10⁹                      |
| the same, plus offload of 20 packets                                                                                          | quicly                                    | 431 Mbit/s                                          | 8.0 × 10⁹                       |
| the same, plus 1,460-octet packets                                                                                            | quicly                                    | 466 Mbit/s                                          | 7.4 × 10⁹, 10,000 per packet    |
| [KIT, 2025][kit]: Xeon W-2145 at 3.7–4.5 GHz, 10 Gbit/s, Linux 5.15, CUBIC, transport only, limited by one core of the sender | ngtcp2, without and with offload          | 3.7, 4.94 Gbit/s                                    | 1.74 s/GiB with it              |
| the same                                                                                                                      | quiche, without and with offload          | 3.5, 4.16 Gbit/s                                    | 2.06 s/GiB with it              |
| the same, **9,000-octet** packets                                                                                             | ngtcp2; lsquic; quiche                    | 9.97; 9.19; 5.84 Gbit/s                             | network limit reached by ngtcp2 |
| [TUM, 2024][kempf]: EPYC 7543, 10 Gbit/s, Linux 5.10                                                                          | lsquic, quiche, msquic                    | 10–20% more goodput with a cipher that does nothing | —                               |
| [TUM, 2026][mpg]: Xeon Gold 6421N, Linux 6.1, 1 GiB files                                                                     | msquic, several threads                   | up to 8.3 Gbit/s; 1.7 × from offload on both sides  | —                               |
| the same                                                                                                                      | lsquic with kernel bypass                 | 10.8 Gbit/s, 3 ×                                    | —                               |
| [Google, 2017][google]: YouTube servers, before IETF QUIC                                                                     | Google's stack against TLS over TCP       | 3.5 × the CPU, then 2 × after tuning                | —                               |

1.74 s per GiB is **1.9 µs per 1,200 octets**. [Our measurement](./quic.md#cost-of-packet-protection) of sealing with the header is 0.21 µs, on a different and faster processor.

Conclusions that survive the differences in hardware:

- **Offload on the send side gives a fifth to four fifths.** It is the first optimization, and it is why `poll` must fill many datagrams at once.
- **Fewer acknowledgements help both ends.** Fastly gained 22% from one `ACK` in ten. The extension to ask for it has [expired as a draft][ackfreq], so a client can only choose its own rate, and should not leave the recommended two without a measurement.
- **Bigger packets help more than anything,** but the Internet carries about 1,450 octets.
- **The receiver limits a fast client.** A [study with cURL and browsers][enough] found up to 45.2% lower rates than HTTP/2 on fast links and blames the receiver: too many packets delivered one by one, and acknowledgements made in user space.
- **Pairs matter.** The KIT matrix has 3.96 Gbit/s with quiche sending to ngtcp2, and 3.19 in the other direction. No single number describes a library.

No published figure with usable conditions was found for s2n-quic or for OpenSSL's stack. For the latter, curl's maintainer reported in January 2025 that ngtcp2 is [2–4 times faster on upload, and that OpenSSL uses "25x the amount of memory" in some tests][curl-25].

---

## What to take from each

| From        | Take                                                                                                          | Leave                                                               |
| ----------- | ------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| quinn-proto | the call shape; ranges in the send buffer; `max_datagrams` in the transmit call                               | reference-counted input; no cap by default on the connection window |
| ngtcp2      | the caller owns stream bytes; free lists; a token bucket for odd frames; small fixed limits                   | 48 callbacks, some of them optional                                 |
| quicly      | the flat sent map                                                                                             | the clock callback                                                  |
| s2n-quic    | reassembly in regions at fixed offsets; RFC text quoted next to the code that satisfies it, checked by a tool | per-component packet maps                                           |
| msquic      | pools per partition; two send modes, copied and lent                                                          | its threads                                                         |
| quic-go     | skipped packet numbers with [growing gaps][go-skip]                                                           | a timer object per connection                                       |
| lsquic      | —                                                                                                             | retransmitting packets                                              |
| OpenSSL     | control frames regenerated from current state                                                                 | the reactor inside `SSL_read`                                       |

The practice of s2n-quic is worth copying literally: the `//=` comments seen in its [reassembler][s2n-reasm] name a section and quote the sentence, and a [compliance report][s2n-compliance] lists what has no code.

---

## Bind or write?

ngtcp2 is the only one to consider for binding. It is C, sans-I/O, and MIT-licensed; its [README][ng-readme] lists glue for both libraries that [`sparkles:tls`](./tls.md) binds: AWS-LC from 1.39, and OpenSSL from 3.5, the latter still marked "experimental".

| Question                 | Binding to ngtcp2                                                                                                                                  | Writing the engine in D                                                                                   |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| Time to a correct client | Short. Recovery, streams, IDs, migration and both versions arrive tested                                                                           | Long: about [10,000 lines and as many of tests](./quic.md#size-of-the-work)                               |
| `@nogc nothrow`          | Satisfied: C functions, `extern(C) nothrow @nogc` callbacks                                                                                        | Satisfied by construction                                                                                 |
| `@safe`                  | Every call and callback is a `@trusted` seam; stream bytes are held by raw pointer until acknowledged                                              | The core can be `@safe`; stream bytes are move-only blocks                                                |
| Allocation bound         | A cap through `ngtcp2_mem`, and free lists that become warm; reordering allocates                                                                  | Everything sized at connect time or drawn from the loop's pool                                            |
| Virtual-time tests       | **Possible**: time is an argument, randomness a callback                                                                                           | Possible                                                                                                  |
| Owned-buffer sends       | **Direct**: packets are written into the caller's buffer                                                                                           | The same                                                                                                  |
| TLS                      | A second library, one per TLS backend, "experimental" for our default one, which knows the [OpenSSL traps][ng-ossl]; it must share our `SSL` setup | One D adapter of about 270 lines, tested on both backends                                                 |
| Errors                   | Integer codes, partly through callbacks                                                                                                            | `Expected` with typed errors                                                                              |
| Security fixes           | Two advisories so far; upstream finds them, we must ship them                                                                                      | Ours to find. The [attack table](./quic.md#attacks-and-the-rule-that-stops-each) is the minimum test plan |
| Portability and build    | Two more C libraries on every platform, Android and Windows included                                                                               | None                                                                                                      |
| Congestion control       | Reno, CUBIC, BBR                                                                                                                                   | NewReno first                                                                                             |
| Following the standards  | Upstream's schedule                                                                                                                                | Ours: multipath and extensions are work each time                                                         |

**Verdict.** The two arguments that decided against [nghttp2](./nghttp2.md#bind-or-write), a hidden clock and output from the library's own memory, do not apply here. What remains for writing is `@safe`, one build without extra C libraries, and a bound that is ours. What stands against it is a security surface: GitHub lists 68 advisories for eight of the nine projects, and the change log of OpenSSL 3.5 adds eleven QUIC entries for 2026 alone.

So take it in two steps. **Define the engine interface of [quic.md](./quic.md#recommended-engine-in-d) now, and let ngtcp2 implement it first,** behind an experimental flag, so that HTTP/3, QPACK, the UDP driver and connection racing can be built and tested against real servers. **Write the D engine behind the same interface,** with ngtcp2 as the [differential oracle](./nghttp2.md#bind-or-write) and link partner, and switch when it passes the simulator and the attack table. If the second step is never worth it, nothing above it changes. If the project wants no C dependency even for a while, the order is the simulator, then the engine, and HTTP/3 waits.

---

## Key design decisions and trade-offs

| Decision                                 | Who                            | Rationale                                    | Trade-off                                                                |
| ---------------------------------------- | ------------------------------ | -------------------------------------------- | ------------------------------------------------------------------------ |
| No I/O, time as an argument              | ngtcp2, quinn-proto            | any loop, deterministic tests                | the caller writes the driver and must call everything in the right order |
| Library owns threads and sockets         | msquic                         | performance without work for the application | no place in somebody else's loop                                         |
| I/O inside application calls             | OpenSSL                        | `SSL_read` keeps working                     | timers starve unless the application keeps calling                       |
| Stream bytes stay with the application   | ngtcp2, quicly                 | no copy, no second buffer                    | lifetime until acknowledgement leaks into the API                        |
| Copy stream bytes on write               | msquic by default, quic-go     | simple lifetime                              | memory equal to the send window, one more pass over the data             |
| Retransmit whole packets                 | lsquic                         | no assembly on loss                          | splitting, cutting and stale control values                              |
| Keep received packets instead of copying | quinn-proto, OpenSSL           | no copy on arrival                           | one octet pins a packet                                                  |
| Fixed regions for reassembly             | s2n-quic                       | bounded by the window                        | a copy                                                                   |
| Callbacks for events                     | ngtcp2, msquic, lsquic, quicly | no event storage                             | re-entrancy rules                                                        |

## Not verified

- No library was benchmarked here. Allocation behaviour is from reading, and hot paths may differ.
- The derived costs rest on each source's statement that one sender core was saturated.
- That ngtcp2 fits behind the proposed interface is a reading of its header, not an experiment. A binding of about 1,000 lines is a guess.
- The advisory count covers GitHub's advisories and the QUIC entries in OpenSSL's change log for 3.5, up to December 2026.

## Sources

- Source trees at the revisions linked above
- Measurements: [Fastly][fastly], [König et al., Networking 2025][kit], [Kempf et al., Networking 2024][kempf], [Späth et al., NOMS 2026][mpg], [Zhang et al., WWW 2024][enough], [Langley et al., SIGCOMM 2017][google]
- curl on OpenSSL's stack: [January 2025][curl-25], [January 2026][curl-drop]
- [RFC 9000][r9000-13.3]
- Related: [QUIC transport](./quic.md), [sans-I/O cores](./sans-io.md), [nghttp2](./nghttp2.md), [benchmarks](./benchmarks.md)

<!-- References -->

[a-quinn-pin]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-qfwj-vfxf-92j2
[ackfreq]: https://datatracker.ietf.org/doc/draft-ietf-quic-ack-frequency/14/
[curl-25]: https://curl.se/mail/lib-2025-01/0008.html
[curl-drop]: https://daniel.haxx.se/blog/2026/01/17/more-http-3-focus-one-backend-less/
[enough]: https://arxiv.org/abs/2310.09423
[fastly]: https://www.fastly.com/blog/measuring-quic-vs-tcp-computational-efficiency
[go-const]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/internal/protocol/params.go#L12-L98
[go-lost]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/send_stream.go#L983-L1021
[go-packet]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/internal/ackhandler/packet.go#L16-L28
[go-pool]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/internal/udp/buffer_pool.go#L69-L92
[go-reno]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/internal/ackhandler/sent_packet_handler.go#L155-L165
[go-skip]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/internal/ackhandler/packet_number_generator.go#L8-L60
[go-timer]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/connection.go#L585
[google]: https://networks.cs.northwestern.edu/CS497-s22/papers/sigcomm17-quic.pdf
[kempf]: https://www.net.in.tum.de/fileadmin/bibtex/publications/papers/kempf2024quiccrypto.pdf
[kit]: https://networking.ifip.org/2025/images/Net25_papers/1571125566.pdf
[lsq-in]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/include/lsquic.h#L1613
[lsq-lost]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/src/liblsquic/lsquic_send_ctl.c#L1590-L1599
[lsq-malo]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/src/liblsquic/lsquic_malo.h#L3
[lsq-mem]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/include/lsquic.h#L1366
[lsq-out]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/include/lsquic.h#L1470-L1486
[lsq-po]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/src/liblsquic/lsquic_packet_out.h#L72-L185
[lsq-tick]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/include/lsquic.h#L2414
[lsquic]: https://github.com/litespeedtech/lsquic/tree/c2cec6d18608432039ff414d503edca9326a3cc1
[mpg]: https://doi.org/10.1109/noms69089.2026.11668379
[ms-const]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/quicdef.h#L230-L240
[ms-custom]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/docs/Execution.md?plain=1#L119-L123
[ms-exec]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/docs/Execution.md?plain=1#L74
[ms-pools]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/partition.c#L36-L46
[ms-recv]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/recv_buffer.c#L6-L38
[ms-retx]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/loss_detection.c#L678-L740
[ms-sent]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/sent_packet_metadata.h#L140-L167
[ms-streams]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/docs/Streams.md?plain=1#L49-L64
[ms-worker]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/worker.c#L6-L20
[msquic]: https://github.com/microsoft/msquic/tree/26aef1155cc92466bd1d9e462343737dc1dcb36a
[ng-const]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/ngtcp2_conn.h#L71-L106
[ng-dcid]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/ngtcp2_dcidtr.h#L42-L45
[ng-expiry]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/includes/ngtcp2/ngtcp2.h#L4783
[ng-frc]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/ngtcp2_frame_chain.h#L89
[ng-keep]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/includes/ngtcp2/ngtcp2.h#L5339-L5342
[ng-mem]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/includes/ngtcp2/ngtcp2.h#L160-L185
[ng-ossl]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/crypto/ossl/ossl.c#L1008
[ng-pool]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/ngtcp2_objalloc.h#L39-L47
[ng-read]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/includes/ngtcp2/ngtcp2.h#L4360-L4362
[ng-readme]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/README.rst?plain=1#L61-L72
[ng-rtb]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/ngtcp2_rtb.h#L93
[ngtcp2]: https://github.com/ngtcp2/ngtcp2/tree/4f5ce7f003b4a2ef8796022ca24b0d52c935c158
[o-assist]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/doc/man7/openssl-quic.pod?plain=1#L413-L422
[o-cc]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/quic/quic_channel.c#L242
[o-changes]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/CHANGES.md
[o-lost]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/quic/quic_fifd.c#L127-L210
[o-reactor]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/include/internal/quic_reactor.h#L21-L45
[o-rxe]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/quic/quic_record_rx.c#L525-L536
[o-txe]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/quic/quic_record_tx.c#L215-L226
[o35]: https://github.com/openssl/openssl/tree/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/quic
[q-buf]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/send_buffer.rs#L7-L33
[q-config]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/config/transport.rs#L374-L416
[q-event]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/mod.rs#L1155
[q-lib]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/lib.rs#L3-L5
[q-sent]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/spaces.rs#L289-L312
[q-timeout]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/mod.rs#L387-L397
[q-transmit]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/mod.rs#L469-L475
[qc-const]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/lib.rs#L439-L517
[qc-recv]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/lib.rs#L2920
[qc-send]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/lib.rs#L3928
[qc-sent]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/recovery/mod.rs#L452-L484
[qc-timeout]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/lib.rs#L7258-L7274
[ql-now]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/deps/quicly/include/quicly.h#L375-L378
[ql-send]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/deps/quicly/include/quicly.h#L1408-L1409
[ql-sentmap]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/deps/quicly/include/quicly/sentmap.h#L104-L109
[quicgo]: https://github.com/quic-go/quic-go/tree/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2
[quiche]: https://github.com/cloudflare/quiche/tree/39247d722b59b470723cc4dad51ed2bad9f63d46
[quicly]: https://github.com/h2o/h2o/tree/52a347613224200d184b8272815bc5fa8cdd5878/deps/quicly
[quinn]: https://github.com/quinn-rs/quinn/tree/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto
[r9000-13.3]: https://www.rfc-editor.org/rfc/rfc9000#section-13.3
[s2n]: https://github.com/aws/s2n-quic/tree/9e82209742663c09710813ca28244b5ffc6e5cd9
[s2n-cid]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/quic/s2n-quic-transport/src/connection/peer_id_registry.rs#L46-L52
[s2n-clock]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/quic/s2n-quic-core/src/time/clock.rs#L17-L22
[s2n-compliance]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/docs/dev-guide/ci.md?plain=1#L46
[s2n-endpoint]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/quic/s2n-quic-core/src/endpoint/mod.rs#L92-L130
[s2n-reasm]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/quic/s2n-quic-core/src/buffer/reassembler.rs#L29-L48
[s2n-sent]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/quic/s2n-quic-core/src/recovery/sent_packets.rs#L18-L36
[s2n-tx]: https://github.com/aws/s2n-quic/blob/9e82209742663c09710813ca28244b5ffc6e5cd9/quic/s2n-quic-transport/src/sync/data_sender/transmissions.rs#L18-L30
[x-io]: ./quic-experiments/openssl-interop.d
