---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — Testing and evidence

## Introduction

HTTP has many good implementations and many recorded attacks, and both are sources of
expected results that do not depend on this code. This page names those sources, says what
each can and cannot show, lists the check that would falsify each requirement, and holds
the evidence.

Three kinds of doubt need three kinds of test. Does the engine read bytes as the standard
says? Vectors and other implementations answer that. Does the driver survive a peer that is
slow, silent, hostile or gone? A scripted peer on a simulated network answers it, in virtual
time, so that a 60 s deadline costs nothing. Does the model of the network tell the truth?
The same scenarios on a real socket answer that.

## 1. Oracles

| Oracle                    | Expected results come from                                                                                                                                                                      | Independent of             | Cannot show                                       |
| ------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------- | ------------------------------------------------- |
| O1. Vendored vectors      | llhttp's and http-desync-guardian's cases, the web platform tests for responses, the HPACK corpus, frame cases; for each case in which this specification differs, a line names the requirement | this project               | sequences and timing                              |
| O2. Hand-made tables      | this specification, one test row per table row                                                                                                                                                  | the code                   | an error in the reading of the RFC                |
| O3. Other implementations | h11, llhttp and nghttp2 on the same bytes. An input that this library accepts and a stricter one refuses is a finding until explained                                                           | this project               | an error they all make                            |
| O4. Scripted peer         | scripts of steps: expect these bytes, send those, wait, end, reset. Roles, times and segment sizes are data                                                                                     | the driver                 | what kernels do differently                       |
| O5. Real peers            | nginx, H2O, Caddy and curl on loopback; h2spec, h2specd, Http11Probe with a kept list of expected failures and their reasons                                                                    | this project               | rare timing                                       |
| O6. Invariants under fuzz | no crash; no accepted value with CR, LF or NUL; memory below the bound; no wait after a complete message; the same events for every splitting                                                   | expected values altogether | a wrong but well-formed answer                    |
| O7. Counting              | an allocator that counts and can refuse; the simulation's counts of handles, slices and fibers                                                                                                  | attributes such as `@nogc` | memory of the TLS library, which is counted apart |

The scripted peer is tested itself: a script with a wrong expectation must fail. Fuzz targets
exist for the request head, the response head, chunked bodies, both field decoders, the HTTP/2
engine in both roles, the HTTP/3 engine and the URL parser, with a kept corpus, one minute each in CI
and hours in a nightly job. A crash becomes a vector.

## 2. The cancellation sweep

For a scenario, the deterministic scheduler counts the points at which a fiber waits. The scenario is
then run once per point and cancelled there. After each run the counts of O7 are zero, no connection
in the pool has unread bytes, and other exchanges of the scenario gave their full result. The sweep
covers: a cold `GET` over TLS, a reused connection, an upload, a chunked download, a redirect, a retry,
a proxy tunnel, two streams of which one is cancelled, and a server handler during its body and its
response.

## 3. Checks

### General

| Requirement | Check that falsifies it                                                                                                                                                                                 | Oracle |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------ |
| HX1, HX2    | `dub describe` of the core names `sparkles:base` alone; its tests run in an environment without the other libraries                                                                                     | —      |
| HX3         | a compile test calls each public operation from an attributed function                                                                                                                                  | —      |
| HX4 to HX7  | a recorded sequence of inputs replayed gives the same events and bytes; output acknowledged one byte at a time, with the slices compared before and after; time that goes backwards                     | O2, O6 |
| HX8         | every vector whole, one byte at a time, and at each two-part split; a counter of examined bytes stays below four per byte received                                                                      | O1, O6 |
| HX9, HX10   | after each error vector, random further input; fuzzing with assertions and bounds checks on                                                                                                             | O1, O6 |
| HX11, HX12  | the garbage collector's counters and O7 around the second of two equal runs: 1,000 exchanges, 10 at a time, per version                                                                                 | O7     |
| HX13        | the attack scenarios and the largest legal messages against `maxConnectionMemory`; the measured maximum reaches at least half of it; for the defaults it equals a sum made by hand per role and version | O7     |
| HX14, HX15  | the allocator refuses the n-th request, for every n of a scenario; blocks return after 60 virtual seconds                                                                                               | O7     |
| HX16, HX17  | for each row HL1 to HL33 a test of its own: limit minus one, limit, limit plus one, and a declared size far above it that allocates nothing                                                             | O2, O7 |
| HX18, HX19  | one scenario per kind and per value of `processed`; a sentinel in the URL, fields and body that must not appear in the error                                                                            | O4     |

### Messages {#messages}

| Requirement | Check that falsifies it                                                                                                                                                                                                     | Oracle |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------ |
| HM1 to HM4  | each byte value 0 to 255 at the start, middle and end of a method, name, value and target, received and constructed                                                                                                         | O2, O3 |
| HM5         | each owned name in three spellings of case                                                                                                                                                                                  | O2     |
| HM6, HM7    | the head is compared after the body was read; trailers named `content-length`, `host`, `authorization`                                                                                                                      | O4     |
| HM8         | the sensitive value searched in errors, observer output and, on HTTP/2, the wire's index bits                                                                                                                               | O2     |
| HM9         | table of targets, with an absolute URL and a different `Host`                                                                                                                                                               | O2     |
| HM10, HM11  | the product of role, method class, status class, transfer codings and lengths against the table, written out by hand; the desync guardian's cases; `gzip, chunked` with a length, `chunked, chunked`, `identity`, `Chunked` | O1, O2 |
| HM12, HM13  | bodies one byte short and one byte long, both directions, three versions                                                                                                                                                    | O4     |
| HU1 to HU4  | RFC 3986's examples; the web platform's URL cases with, for each, equal result, refused by a named rule, or a finding; a log of every name used in resolution, TLS and `Host` for each accepted URL                         | O1, O2 |
| HU5, HU6    | the examples of RFC 3986 §5.4; built URLs parse back to the same segments                                                                                                                                                   | O1     |

### HTTP/1.1 {#http-1-1}

| Requirement  | Check that falsifies it                                                                                                                                                                                                                                                                                                                                                                                                  | Oracle     |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------- |
| H1P1 to H1P4 | rows P1 to P15, for both roles; the vendored heads; Http11Probe's requests; three interim responses, then a final one; a 101 that nobody asked for                                                                                                                                                                                                                                                                       | O1, O2, O3 |
| H1B1 to H1B3 | chunk sizes at 2<sup>63</sup>−1 and 2<sup>63</sup>, 17 digits, signs, a bare line feed at each line end, wrong bytes after the data; an end at every byte of a chunked and a close-delimited body, with and without the closing alert                                                                                                                                                                                    | O1, O2, O3 |
| H1S1 to H1S5 | the output parsed by h11 and llhttp in their strictest mode; exact bytes for a set of messages; the number of sends on the simulated network                                                                                                                                                                                                                                                                             | O2, O3     |
| H1C1, H1C2   | the table's pairs enumerated; each condition for reuse violated alone                                                                                                                                                                                                                                                                                                                                                    | O2         |
| H1C3, H1C4   | three requests in one segment; a byte, CRLF and an end on an idle connection                                                                                                                                                                                                                                                                                                                                             | O4         |
| H1C5 to H1C7 | early 200, 303 and 413 during an upload; a 200 whose body and whose request's body are both larger than every buffer, read by a caller of `send`; a short early 200 whose caller drops it, and one who calls `finishRequest`; a server that is silent during an upload of 100 s; `Expect` with a server that answers, refuses and stays silent; the refusal is readable by a client that is still sending, over loopback | O4, O5     |
| H1U1 to H1U4 | an answer that lacks either field, names two protocols or another one; a 200, a 426 and an interim response before the 101; offers in a `POST`, with a body, over HTTP/1.0 and without the option; surplus bytes behind both heads, at every split                                                                                                                                                                       | O2, O4     |

### HTTP/2 {#http-2}

| Requirement  | Check that falsifies it                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | Oracle     |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------- |
| H2F1 to H2F6 | the ported cases of h2spec and h2specd; frame vectors; `GOAWAY` at each point of three exchanges                                                                                                                                                                                                                                                                                                                                                                                           | O1, O4, O5 |
| H2H1 to H2H3 | the corpus of 47,142 blocks; every invalid ending of a Huffman string; integers around the limits; size changes down and up between two blocks                                                                                                                                                                                                                                                                                                                                             | O1, O3     |
| H2H4, H2H5   | a table entry of 4,000 bytes indexed 10,000 times; the next request on the connection still decodes; memory at the bound                                                                                                                                                                                                                                                                                                                                                                   | O4, O7     |
| H2H6         | output decoded by nghttp2; the same bytes for the same request at any time; secrets never indexed                                                                                                                                                                                                                                                                                                                                                                                          | O3         |
| H2S1 to H2S7 | a random walk over frames compared with nghttp2's reaction; malformed heads one rule at a time; opening and cancelling 10,000 streams with a handler that ignores cancellation for a second                                                                                                                                                                                                                                                                                                | O3, O4     |
| H2W1 to H2W6 | a peer that never opens its window, opens it by one byte, makes it negative by settings, or does not read while it sends `PING`; ten bodies of which nine are unread, beside an upload; padded frames of ten times the windows; bodies dropped with bytes unread; 100 streams cancelled while a frame is partly sent; a silent connection                                                                                                                                                  | O4, O7     |
| H2B1 to H2B3 | each event repeated until the connection closes, with the expected count; the same events mixed with completed exchanges; 10,000 ordinary exchanges with browsers' and curl's habits stay above 180; 10,000 events of 20 bytes on one stream; a browser that cancels 100 streams and opens 100 more; a client that returns credit every 4 KiB during and after a download of 100 MiB; a peer that never acknowledges the settings, and one that goes on sending on a stream that was reset | O4, O5     |

### HTTP/3 {#http-3}

| Requirement        | Check that falsifies it                                                                                                                                                  | Oracle     |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------- |
| H3E1 to H3E5, H3E8 | the engine on scripted streams: every order of the control streams, every split of a frame, h3spec's list turned round; the QPACK files and nghttp3                      | O1, O3, O4 |
| H3E6, H3E7         | a lent block is overwritten after its return, under loss; `GOAWAY` with a number below, equal to and above that of a running request                                     | O4         |
| H3U1, H3U2         | UDP that is dropped, refused, or works after 200 ms and after 300 ms; the times of the next attempts                                                                     | O4         |
| H3U3               | written with its contract                                                                                                                                                | —          |
| H3Z1 to H3Z4       | an unmarked request never leaves early; accepted, refused, a changed limit, and 425; the request reaches the server's handler once in each case where the server refused | O4, O5     |

### Client {#client}

| Requirement  | Check that falsifies it                                                                                                                                                                                                                                                                                                  | Oracle |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------ |
| HC1 to HC7   | leaving the scope with exchanges in every state; the log of decisions for a redirect to another origin; responses dropped unread at every point                                                                                                                                                                          | O4, O7 |
| HC8 to HC11  | every way a body can end early; a body one byte above the maximum, announced and not; a reader that stops for a virtual hour while the sender is held within the window                                                                                                                                                  | O4, O7 |
| HC12 to HC15 | pairs of requests that differ in one part of the key never share a connection; ten requests with a limit of two, their order; a waiter served by the connection that becomes free first; idle connections to 256 origins, then a request to another; late bytes on an idle connection                                    | O4     |
| HC16 to HC19 | ten requests at once to an unknown origin that turns out to be each version; a server with a limit of one stream; a server that closes after each handshake; the request that dials first is cancelled, and the handshake fails, with 100 waiting; a server that announces no streams and goes away, on every connection | O4     |
| HC20, HC21   | one silent peer per phase, with the exact virtual time of the failure; interim responses every 10 s; the [cancellation sweep](#_2-the-cancellation-sweep)                                                                                                                                                                | O4, O7 |
| HC22 to HC25 | the peer dies before, during and after the request, with new and reused connections, for every method, with replayable and other bodies; the count of requests that a server saw                                                                                                                                         | O4     |
| HC26 to HC29 | redirect chains over origins that differ in scheme, host or port, out and back, with credentials of each kind; a loop; a form that redirects to its own URL; 303 followed by 307, and the count of `POST`s that the servers saw; every status and method                                                                 | O2, O4 |
| HC30, HC31   | environments with their expected configuration, from Go's documented cases; a proxy that answers 407, 200 with surplus bytes, and 302; the bytes the proxy and the origin saw                                                                                                                                            | O1, O4 |
| HC32         | names that resolve to private, mixed and changing addresses; a redirect to `169.254.169.254` by address, name and mapped form; the attempt log holds none of them                                                                                                                                                        | O4     |
| HC40         | a socket in a temporary directory on each system, clear and with TLS; the `Host` field and the verified name; the resolver, the proxy and the filter saw nothing; two paths for one origin never share a connection; a redirect to another origin leaves the socket; a path that is missing, too long, or a plain file   |
| HC33 to HC35 | each coding with truncated, concatenated and corrupt data; a small body that expands beyond the maximum; brotli with its largest window; peak memory of the decoder                                                                                                                                                      | O2, O7 |
| HC39         | the protocols offered in the handshake; a proxy, for both schemes; a redirect and a dead reused connection before the 101; surplus bytes are the first that the caller reads; the connection is gone from the pool and still counted; silence for an hour of virtual time                                                | O4     |
| HC36, HC37   | the times of a scripted exchange; an observer without operations gives the same object code size as none                                                                                                                                                                                                                 | O4     |
| HC38         | a program without a loop on each system; a call from a fiber fails                                                                                                                                                                                                                                                       | O5     |

### Server {#server}

| Requirement | Check that falsifies it                                                                                                                                                                                                                                                                                         | Oracle     |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------- |
| HV1 to HV5  | a handler that fails beside others that finish; more connections than allowed, held by silent peers in each state (handshake, part of a head, idle), while another peer is served; the system refuses descriptors; 1,000 connections that send a head one byte per second; the wrong protocol on both listeners | O4, O5     |
| HV6 to HV12 | h2spec, Http11Probe; a handler that answers twice, never, too much and too little; a client that leaves; one that only ends its sending direction; a handler that writes once a minute; certificates replaced between handshakes                                                                                | O2, O4, O5 |
| HV13, HV14  | shutdown at every point of an exchange, with a client that then retries elsewhere; refused requests appear in the observer                                                                                                                                                                                      | O4         |
| HV15        | offers accepted, declined and ignored by the handler; shutdown while the other protocol runs                                                                                                                                                                                                                    | O4         |

### Files {#files}

| Requirement  | Check that falsifies it                                                                                                                                                                                                                  | Oracle |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------ |
| HF1 to HF6   | the VFS's [attack table](../base/vfs/testing.md#oracle-1-the-attack-table) as URLs, with each separator and dot encoded once and twice; the names of the published flaws; a sentinel outside the root whose content appears in no answer | O1, O2 |
| HF7 to HF12  | the product of preconditions; ranges at each edge; a table of `Accept-Encoding`; variants that are older, are links to outside, or are missing; two saves within one second                                                              | O2, O5 |
| HF13 to HF16 | a file that shrinks, grows, is rewritten, and is replaced by a rename while a slow client reads; 100 streams of large files without credit, with the memory held; the root replaced during a download; no descriptors left               | O4, O5 |

## 4. Evidence ledger

The messages and the HTTP/1.1 engine are implemented, and nothing else. The research measured other implementations and
tried parts of the design in programs under `docs/research/http`; those are the reason for the
requirements and not evidence that they are met.

| Requirements               | Status                                                                | Evidence                                                                                                                                                                                                                                                             |
| -------------------------- | --------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| HX12 to HX15, HX17 to HX19 | not started                                                           | —                                                                                                                                                                                                                                                                    |
| HX1 to HX11, HX16          | implemented for HTTP/1.1                                              | `http1.attributes`, `http1.head.linear`, `http1.vectors.everySplit`, `http1.fuzz.short`, `http1.fuzz.long`, `http1.noMemory`, `limits.ranges`; `libs/http/fuzz/fuzz.d` with four targets                                                                             |
| HM1 to HM13                | implemented for HTTP/1.1; not: the option of HM13                     | `fields.Fields.everyByte`, `fields.Fields.owned`, `fields.Fields.sensitive`, `framing.bodyLength`, `http1.targets`, `http1.send.wrongLength`; 162 cases in `libs/http/test/vectors/http-desync-guardian.txt`                                                         |
| HU1 to HU3, HU5, HU6       | implemented                                                           | `url.vectors` with 506 cases in `libs/http/test/vectors/urls.txt`, `url.hosts`, `url.everyByte`, `url.resolveReference.rfc3986`, `url.buildUrl`                                                                                                                      |
| H1P, H1B, H1S, H1C, H1U    | implemented in the engine; the waits and the closing are the driver's | 188 cases in `libs/http/test/vectors/llhttp.txt`, `states.everyPair`, `http1.limits`, `http1.reuse.client`, `http1.reuse.server`, `http1.idleWatch`, `http1.earlyResponse`, `http1.refusals`, `http1.upgrade.client`, `http1.upgrade.server`, `http1.respond.noBody` |
| H2F to H2B                 | not started                                                           | feasibility: [HPACK](../../research/http/hpack.md)                                                                                                                                                                                                                   |
| H3E to H3Z                 | not started                                                           | feasibility: [HTTP/3](../../research/http/http3.md)                                                                                                                                                                                                                  |
| HC1 to HC40                | not started                                                           | —                                                                                                                                                                                                                                                                    |
| HV1 to HV15, HF1 to HF16   | not started                                                           | feasibility: [static files](../../research/http/static-files.md)                                                                                                                                                                                                     |

`libs/http/tools/compare-parsers.d` is the comparison with other parsers. On January 1, 2027 it ran over the
2,302 requests and 2,034 responses that the fuzzer had kept, with llhttp 9.4.1 and h11. h11 saw the same
messages in all of them. Where llhttp read an input otherwise, or refused what this library accepts, one of
HM3, HM7, HM10, HM11, H1B1, H1C2, P1, P2, P6 and P10 or RFC 9110 decides. Of the 102 messages that the engine wrote for the product of its options, both read every one alike.

`sparkles:http-legacy` is the server that this specification replaces. Its behaviour against these rules is recorded in the
[baseline](../../research/http/sparkles-baseline.md) and does not count here.
