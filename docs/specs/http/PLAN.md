---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — Delivery plan

## Introduction

This plan orders the work on HTTP. At its start, the Sparkles event loop can only connect
to an IPv4 address. At its end there are a client and a server for three versions of HTTP.
It is the tracker for the [HTTP specification](./SPEC.md) and for what that needs from
others: [event-horizon's networking](../event-horizon/networking.md),
[`sparkles:tls`](../tls/SPEC.md), [`sparkles:quic`](../quic/SPEC.md), [two VFS
operations](../base/vfs/PLAN.md#m6-files-by-path-for-servers) and
[`http-server`](../http-server/SPEC.md).

The work is divided into slices, numbered from S1, and each ends with something that runs:
S3 is an HTTPS client that a program can use. The client comes before the server, because
more programs need one. The simulated network and the fuzzers are built before the
protocol code they test, not after.

Slices S1 to S5, S7 and S12 are described in detail. The others list only what they must
deliver, and the contracts they lack are written and reviewed before they start.

The numbers name the slices and not their order. WebSocket, S12, was last when the plan
was made. The terminal's Rex client needs it before anything needs a pool or HTTP/2, so its
engine now comes after S3a, and its client after S3b.

Below are the platforms, the gate before the first slice, the slices, and their state.

## Platforms

Linux, macOS, Android and Windows are the targets of the client, in this order. A slice is
finished when its checks pass on Linux and macOS, and on Android and Windows where the
table says so.

| System  | Loop backend          | Where the checks run                                                                    | Needed from        |
| ------- | --------------------- | --------------------------------------------------------------------------------------- | ------------------ |
| Linux   | io_uring              | CI, x86_64 and aarch64                                                                  | S1                 |
| macOS   | kqueue                | CI, and a Mac over SSH                                                                  | S1                 |
| Android | kqueue over libkqueue | the emulator from the `android` shell; the same backend on Linux in CI for every check  | S3, before Windows |
| Windows | completion ports      | CI; Wine from the `win32-cross` shell for a quick answer, never as evidence for sockets | S3                 |

## Stage 0

No slice starts before this gate.

- [x] The owner settled scope, packages, defaults and order in the design discussion
      ([decisions](./decisions.md)).
- [x] A reader who has not seen the discussion restates the opening correctly. Two readers
      did, on 2026-12-31; what misled them is corrected.
- [x] Reviewers other than the author found no blocker that is still open, and their findings
      are dispositioned: two reviews and a re-check of the corrections, on 2026-12-31.
- [x] The owner accepted the specification, the proposed decisions included, on 2026-12-31.
- [x] The publication checks pass, on 2026-12-31.

## Slices

### S1: Streams that a protocol can use

**Obligations:** EHN1 to EHN15, EHN45 to EHN47; EHN38 to EHN42 without `SimResolver`; EHN44.
**Prerequisite:** the socket corrections of pull request 852. **Deliverable:** both IP
families and Unix-domain sockets, owned streams, options, gathering send, half-close, error kinds; a receiver that
lends from memory of the connection; handing a stream to a child fiber; a simulated network
with capacities, segment sizes, latency and scripted peers, whose waits can be cancelled.
Every user of `Stream` in the repository moves. **Acceptance:** the checks of
[networking](../event-horizon/networking.md#_10-verification) on io_uring and kqueue. They
also run on Windows and over libkqueue, where each failure is listed and closed by S3e at
the latest. The shared scenarios give the same results on `SimNet` and loopback.
**Excludes:** shared buffer rings (EHN16 to EHN18), datagrams.

### S2: Names, and TLS

Two parts that can be built at the same time. **Prerequisite:** S1 for the connector and for
the stream adapter; the resolver and the TLS engine need nothing from it. The stream adapter
also needs the threads that can be abandoned, which S2a builds first.

- **S2a, names.** EHN19 to EHN31 and `SimResolver`. **Acceptance:** the table of scenarios
  with exact times, on the racer and on the connector; an abandoned lookup under
  AddressSanitizer.
- **S2b, TLS.** TLE, TLV, TLC, TLA, TLL. Two feasibility runs came first and succeeded: a
  handshake [paused for a verdict](../../research/http/platforms.md#keep-it-off-the-loop) in
  each TLS library, and the platform's verdict on Android
  ([TLS-D4](../tls/decisions.md#tls-d4-trust-on-android-accepted)). **Acceptance:** the
  [TLS checks](../tls/testing.md) for both libraries. **Excludes:** TLQ.

### S3: The HTTPS client, HTTP/1.1

**Obligations:** HX1 to HX19 as far as HTTP/1.1 goes; HM1 to HM13; HU1 to HU6; H1P, H1B, H1S,
H1C and H1U for the client; HC1 to HC40 without HC16, HC17 and the parts about HTTP/2 and HTTP/3.
**Prerequisites:** S1, S2. In this order:

1. **S3a, the core.** Messages, URLs, the body-length decision, the HTTP/1.1 engine for both
   roles, limits. The vendored vectors, the state table, split invariance, the fuzz targets
   and the comparison with other parsers. No event loop.
2. **S3b, one connection.** The client with a new connection for every exchange: bodies,
   deadlines, cancellation, [upgrades](./client.md#hc39-upgrade), the address filter and
   [Unix-domain sockets](./client.md#hc40-unix), on `SimNet` with the scripted peer, then on
   loopback with TLS.
3. **S3c, the whole client.** Pool, retries, redirects, credentials, proxies, observer,
   blocking entry point.
4. **S3d, decoding.** `sparkles:content-coding` and HC33 to HC35.
5. **S3e, other systems.** Android: an example in an APK fetches an HTTPS URL on the emulator.
   Windows: the same checks in CI.

**Acceptance:** the [client checks](./testing.md#client), the cancellation sweep, the memory
checks, and a download of 1 GiB compared byte by byte on each system. The API is used by at
least one application of the repository before the slice is closed. **Excludes:** EHN16 to
EHN18, unless measurements in S3b show that idle memory needs them at once.

### S4: Field compression and frames

**Obligations:** H2H1 to H2H6, H2F, H2S, H2W, H2B for both roles, on the engine alone.
**Prerequisite:** S3a. **Acceptance:** the compression corpus; the ported h2spec cases of both
directions as scripts; a differential run against nghttp2 with random frames and random
splitting; every row of the attack table with the memory bound measured. **Excludes:** the loop.

### S5: The client, HTTP/2

**Obligations:** HC13, HC16, HC17 and the HTTP/2 parts of the others; EHN16 to EHN18.
**Prerequisites:** S3, S4. **Acceptance:** the client checks of S3 repeated over HTTP/2;
`h2specd`; downloads from nginx, H2O and Caddy; throughput and memory next to curl on the
[benchmark](../../research/http/benchmarks.md) of the research, recorded and not gated.

### S6: HTTP/3 through ngtcp2

**Obligations:** EHN32 to EHN35, EHN43; TLQ1 to TLQ3; QC and QE on ngtcp2; H3E; H3U1, H3U2;
last, H3Z1 to H3Z3. **Prerequisite:** S5. **Before it starts:** the page for the driver's
timers and pacing. **Acceptance:** the engine on scripted streams; downloads under loss from
nginx, Caddy and H2O; early data accepted and refused by Caddy. **Excludes:** H3U3, and the
server (S11).

### S7: The server and `http-server`

**Obligations:** HV, HF, HSA, H1C and H2 for the server role in full; VFS M6. **Prerequisites:**
S3, S4; independent of S6. **Acceptance:** h2spec and Http11Probe with their expected results
listed; the slow-peer and flood scenarios with 1,000 connections; the checks of `http-server`;
the client against the server on every system. The old server is then removed
([HTTP-D18](./decisions.md#http-d18-the-old-server-is-replaced-accepted)).

### S8: The QUIC engine in D

**Obligations:** QCORE, QTIME, QOUT, TLQ4 on an engine of our own. **Begins with** the
codecs of the unmerged QUIC branch, with their pages and history; that part can land at any
time. **Prerequisite:** S6. Its slices and contracts are planned when S6 is done.

### S9: Discovery

**Obligations:** H3U3, whose contract is written first. **Prerequisite:** S6, and measurements
that show HTTP/3 to be worth finding.

### S10: Zero-copy

**Obligations:** EHN36, EHN37. **Prerequisites:** S5, S7. **Acceptance:** the measured gain on the
workloads of the research, or the option stays off. EHN37 is tested in a virtual machine and is
experimental until it ran on a real card.

### S11: HTTP/3 in the server

**Obligations:** HV and HF over HTTP/3; H3Z4; the listening side of QUIC: one socket for many
connections, routing by connection identifier, address validation and refusal under load.
That contract is written first. **Prerequisites:** S6, S7. **Acceptance:** the client of S6 and
one foreign client against the server, under loss; the attack table of the
[QUIC research](../../research/http/quic.md) for the server role.

### S12: WebSocket

**Obligations:** the [WebSocket specification](../websocket/SPEC.md). In this order:

1. **S12a, the engine,** for both roles. It needs nothing from HTTP.
2. **S12b, the client.** **Prerequisite:** S3b.
3. **S12c, Rex.** The terminal's Rex client runs on S12b, in one thread with one event loop,
   and its own sockets, TLS and WebSocket code is deleted. **Prerequisite:** the Rex client
   is on the main branch.
4. **S12d, the server.** **Prerequisite:** S7.

**Acceptance:** the checks of that specification for each part. For S12c also: a keystroke
leaves at once and not at the next turn of a timer, and a server that stops reading delays no
other connection and loses no part of a message.

## Progress

| Slice      | State       | Pull requests                                                    |
| ---------- | ----------- | ---------------------------------------------------------------- |
| S1         | done        | 852 and 854 (prerequisites), 863                                 |
| S2a        | done        | 863                                                              |
| S2b        | done        | 863 (Linux and macOS), and the one that adds Android and Windows |
| S3a        | done        | the one that finishes S2b                                        |
| S12a       | done        | the same                                                         |
| S3b        | done        | the same                                                         |
| S12b       | done        | the same                                                         |
| S12c       | done        | the same                                                         |
| all others | not started | —                                                                |
