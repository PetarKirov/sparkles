# HTTP/3: the Layer Above QUIC

What an HTTP/3 implementation has to decide once a QUIC engine exists: framing, QPACK, how a client finds out that a server speaks it, and whether that is worth the work.

| Field           | Value                                                                                                                                                                             |
| --------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Question        | How much of `sparkles:http` do versions 1.1, 2 and 3 share; what does the smallest correct client need; when should it try UDP                                                    |
| Normative text  | [RFC 9114][r9114] (HTTP/3), [RFC 9204][r9204] (QPACK), [RFC 7838][r7838] (Alt-Svc), [RFC 9460][r9460] (HTTPS records), [RFC 8470][r8470], [RFC 9218][r9218], [RFC 9297][r9297]    |
| Libraries read  | [nghttp3][nghttp3], [ls-qpack][lsqpack], [quiche `h3`][quiche], [h3][h3rs], [quic-go `http3`][quicgo], [msh3][msh3], .NET, [neqo][neqo], [aioquic][aioquic]                       |
| Clients read    | curl, Chromium, Firefox, .NET, quic-go, reqwest                                                                                                                                   |
| Experiment      | [`qpack-cost.d`](./h3-experiments/qpack-cost.d), and local exchanges between curl, Caddy, nginx and H2O                                                                           |
| Companion pages | [QUIC transport](./quic.md), [QUIC implementations](./quic-implementations.md), [HPACK](./hpack.md), [name resolution](./name-resolution.md), [client policy](./client-policy.md) |

**Last reviewed:** December 31, 2026

---

## Overview

### What it solves

HTTP/2 multiplexes requests over one ordered octet stream, so one lost packet delays every response behind it. HTTP/3 gives each request a QUIC stream of its own. QUIC takes over multiplexing, flow control, stream reset and liveness, and the HTTP layer becomes smaller than that of HTTP/2: seven frame types, a compression scheme that tolerates reordering, and a control stream.

### What the evidence says, in short

- **The HTTP layer is the small part.** quic-go's `http3` package has 5,982 lines without tests, .NET's two client files 2,599, both on top of a separate QUIC stack. The cost of HTTP/3 lies in [QUIC](./quic.md).
- **A static-only QPACK is normal practice.** curl, .NET, Kestrel, quic-go, h3, quiche and aioquic all advertise a dynamic table of 0. Browsers advertise 64 KiB.
- **For our main workload it costs little:** about 45 octets per response and 30 per request, [measured](#what-capacity-0-costs).
- **Most hosts that our programs talk to do not offer HTTP/3.** GitHub's API and the Nix caches do not; the D package registry and Google's APIs [do](#what-our-programs-would-reach).
- **On a fast link it is slower than HTTP/2** in every published comparison found here. It helps with high latency and, with many concurrent streams, high loss.
- **Racing UDP against TCP needs its own timers.** The released curl 8.22.0 falls back after 1.0 s instead of 0.2 s when UDP is dropped [in one common case](#measured-what-a-blocked-udp-port-costs).

---

## RFC 9114 as a list of decisions

### Streams

A request occupies one client-initiated bidirectional stream. Everything else runs over unidirectional streams, each opened with a type.

| Stream                               | Rule                                                                                  | On violation                                            |
| ------------------------------------ | ------------------------------------------------------------------------------------- | ------------------------------------------------------- |
| Control, type `0x00`                 | One per side, first octets are a `SETTINGS` frame, never closed ([§6.2.1][r9114-621]) | `H3_MISSING_SETTINGS`, `H3_CLOSED_CRITICAL_STREAM`      |
| Push, `0x01`                         | Server only, and only after the client sent `MAX_PUSH_ID` ([§4.6][r9114-46])          | `H3_STREAM_CREATION_ERROR`, `H3_ID_ERROR`               |
| QPACK encoder `0x02`, decoder `0x03` | At most one of each per side, never closed ([RFC 9204 §4.2][r9204-42])                | `H3_STREAM_CREATION_ERROR`, `H3_CLOSED_CRITICAL_STREAM` |
| Any other type                       | Abort reading or discard. Never a connection error ([§6.2.3][r9114-623])              | —                                                       |
| Bidirectional, from the server       | Not defined without an extension ([§6.1][r9114-61])                                   | `H3_STREAM_CREATION_ERROR`                              |

A client must allow the server at least three unidirectional streams and should give each at least 1,024 octets of credit ([§6.2][r9114-62]). The type is a variable-length integer and can arrive split, so a stream without a type yet is a state of its own.

Unknown streams are where memory leaks. aioquic kept the state of finished reserved streams for the life of the connection ([GHSA-jcfp-h9cf-vwp4][aio-stream]). The rule for us: stop reading an unknown stream at once and keep nothing but a counter.

### Frames

Each frame has a type and a length, both variable-length integers of up to 62 bits.

| Frame                         | Where it may appear            | Decision for a client                                                            |
| ----------------------------- | ------------------------------ | -------------------------------------------------------------------------------- |
| `DATA`                        | Request stream after `HEADERS` | Pass through as slices; the length is a promise, not an allocation               |
| `HEADERS`                     | Request stream                 | Interim responses, then the final one, then at most one trailer section          |
| `SETTINGS`                    | Control, first and once        | Not acknowledged. Until it arrives, assume the defaults ([§7.2.4.2][r9114-7242]) |
| `GOAWAY`                      | Control                        | See [closing](#closing-and-retry-evidence)                                       |
| `MAX_PUSH_ID`                 | Control, from a client         | Never send it                                                                    |
| `CANCEL_PUSH`, `PUSH_PROMISE` | Control; request stream        | Receiving either is an error, because we allowed no push                         |
| Types `0x02 0x06 0x08 0x09`   | Nowhere                        | HTTP/2 left-overs: `H3_FRAME_UNEXPECTED` ([§7.2.8][r9114-728])                   |
| Unknown types                 | Anywhere after `SETTINGS`      | Skip without buffering, and charge a budget                                      |

Two rules are easy to miss. A stream that ends inside a frame is a connection error, `H3_FRAME_ERROR` ([§7.1][r9114-71]). In `SETTINGS`, identifiers that HTTP/2 used and HTTP/3 does not (`0x00`, `0x02` to `0x05`) must be refused with `H3_SETTINGS_ERROR`, while every other unknown identifier must be ignored ([§7.2.4.1][r9114-7241]).

Trusting a declared length has already cost two projects. quiche allocated by it before any payload arrived ([CVE-2026-12523][q-cve-alloc]). aioquic buffered unknown frames whole, with quadratic work ([GHSA-9hhx-9x9j-wqhp][aio-frame]).

### Messages

[RFC 9114 §4.1.2][r9114-412] is short: "Clients MUST NOT accept a malformed response." Malformed means a stream error, `H3_MESSAGE_ERROR`, and the connection survives. The list is that of HTTP/2: field names in upper case, missing, repeated or late pseudo-header fields, connection-specific fields, and a `Content-Length` that differs from the sum of the `DATA` frames. `Transfer-Encoding` does not exist and neither does 101 ([§4.5][r9114-45]). `TE` may only say `trailers`.

The sum check matters most when a response continues over another version. HAProxy turned a declared `DATA` length into an HTTP/1.1 chunk size and then pooled the connection although fewer octets came ([HAProxy page](./haproxy.md)); Envoy passed on a request that consisted of headers only and a non-zero length ([Envoy page](./envoy.md)). Both are [request smuggling](./concepts.md#request-smuggling) from a protocol that is itself immune to it.

A server may answer completely and then stop reading the request with `H3_NO_ERROR`. The client must keep that response ([§4.1][r9114-41]). A client that treats every reset as a failure loses early 401 and 413 answers.

`SETTINGS_MAX_FIELD_SECTION_SIZE` counts decoded octets plus 32 per field ([§4.2.2][r9114-422]) and is advisory. quic-go had bounded only the _encoded_ size. References to static table entries with long names and values expand about 50 times, and the same hole stayed open for trailers for five more months ([CVE-2025-64702][qg-cve1], [CVE-2026-40898][qg-cve2]). The limit has to be checked while each field is produced, in headers and trailers alike.

### Closing and retry evidence

`GOAWAY` changed its meaning. HTTP/2 names the last stream that may have been processed. HTTP/3 names the first one that will **not** be: requests with that identifier or a greater one were not processed ([§5.2][r9114-52]). An implementation shared by both versions must convert at the edge. Later frames may only lower the number, otherwise `H3_ID_ERROR`; a server that drains gracefully starts with 2^62 − 4.

The evidence maps onto the `processed` value proposed in [client policy](./client-policy.md#retries-and-replay):

| Event                                             | `processed` | Source              |
| ------------------------------------------------- | ----------- | ------------------- |
| No stream could be opened; handshake failed       | no          |                     |
| Reset with `H3_REQUEST_REJECTED`                  | no          | [§4.1.1][r9114-411] |
| Stream identifier at or above that of `GOAWAY`    | no          | [§5.2][r9114-52]    |
| Reset with any other code before a final response | unknown     | [§4.1.1][r9114-411] |
| Connection lost or timed out without `GOAWAY`     | unknown     | [§5.2][r9114-52]    |
| Final response received                           | yes         |                     |

A rejected request may be treated "as though they had never been sent at all". quic-go [retries][qg-retry] exactly the first two rows, and curl [marks][cu-refused] the second as a refused stream.

A stale connection looks different here. TCP reports a dead peer with a reset; QUIC reports silence until the idle timeout, or a [stateless reset](./quic.md) if the server still has the key. A pool must therefore compare its own idle time with the _negotiated_ idle timeout before reuse. The local servers announced 30 s (Caddy, H2O) and 75 s (nginx).

### Error codes

`0x100` to `0x110` for HTTP/3 and `0x200` to `0x202` for QPACK ([§8.1][r9114-81]). An unknown code counts as `H3_NO_ERROR`. Codes of the form `0x1f * N + 0x21` are reserved to exercise that rule, as are frame types, stream types and settings of that form.

### What the versions can share

| Part                                      | 1.1 | 2   | 3   | Note                                                                                                                         |
| ----------------------------------------- | --- | --- | --- | ---------------------------------------------------------------------------------------------------------------------------- |
| Message model, method, status, field list | yes | yes | yes | [Semantics versus wire format](./concepts.md#semantics-versus-wire-format)                                                   |
| Field name and value validation           | yes | yes | yes | 2 and 3 also forbid upper case and connection-specific fields                                                                |
| Pseudo-header rules                       | —   | yes | yes | One function, the error code is a parameter                                                                                  |
| Expected body length, `HEAD`, 204, 304    | yes | yes | yes | The sum check is the same for 2 and 3                                                                                        |
| Huffman code, prefixed integers           | —   | yes | yes | See [below](#sharing-code-with-hpack)                                                                                        |
| Static and dynamic table                  | —   | own | own | Different entries, different base index, different eviction rules                                                            |
| Frame header parser                       | —   | own | own | Nine fixed octets against two variable-length integers                                                                       |
| Flow control, stream states, `PING`       | —   | own | —   | QUIC does it                                                                                                                 |
| Pool key, waiting queue, idle limits      | yes | yes | yes | 2 and 3 both hand out stream slots; 3 learns them from `MAX_STREAMS` credit and not from a setting                           |
| Retry evidence, `processed`               | yes | yes | yes | `GOAWAY` converted at the edge                                                                                               |
| Budget for odd behaviour                  | —   | yes | yes | [One budget](./security.md#one-budget-for-odd-behaviour); nghttp3 calls it "glitches", [1,000, refilled at 33/s][ng3-glitch] |

An identifier may exceed 32 bits, and so may a code. Stream identifiers in shared types have to be 64-bit from the start.

---

## QPACK

### The three modes

QPACK moves table updates to a separate stream and lets each field section say how many insertions it depends on ([overview](./hpack.md#qpack)). An endpoint chooses through two settings what its **decoder** will accept.

| Mode                         | Settings                  | What the decoder needs                                                                                                 |
| ---------------------------- | ------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| Static only                  | capacity 0, blocked 0     | A table of 99 constants and Huffman decoding. Every dynamic reference is an error                                      |
| Dynamic, never blocked       | capacity _n_, blocked 0   | The table, encoder-stream parser, acknowledgements and insert-count increments                                         |
| Dynamic with blocked streams | capacity _n_, blocked _m_ | Also a wait list ordered by Required Insert Count; blocked data stays in the flow-control window ([§2.2.1][r9204-221]) |

With capacity 0 the peer's encoder "MUST NOT insert entries into the dynamic table and MUST NOT send any encoder instructions" ([§3.2.3][r9204-323]), and we need not open our own QPACK streams at all ([§4.2][r9204-42]). We must still let the peer open its two.

### What everyone advertises

| Endpoint          | Capacity | Blocked | Source                                                   |
| ----------------- | -------: | ------: | -------------------------------------------------------- |
| curl with nghttp3 |        0 |       0 | [defaults][ng3-default], seen on the wire                |
| .NET `HttpClient` |        0 |       0 | [one setting only][net-settings]                         |
| Kestrel           |        0 |       — | [default][ks-table]                                      |
| quic-go, Caddy    |        0 |       0 | "doesn't use the dynamic table yet" ([source][qg-qpack]) |
| h3 (Rust)         |        0 |       0 | [stateless decoding only][h3-stateless]                  |
| quiche            |        0 |       0 | the decoder ["doesn't use this table yet"][q-dyn]        |
| aioquic           |        0 |       0 | [source][aio-default]                                    |
| HAProxy           |        0 |   4,096 | [source][ha-qpack]                                       |
| nginx             |    4,096 |     128 | [capacity][ngx-cap], [blocked = streams][ngx-blocked]    |
| LSQUIC            |    4,096 |     100 | [source][ls-qpack-def]                                   |
| H2O               |   16,384 |     100 | seen on the wire, 2.3.0 of October 27, 2026              |
| Chromium          |   65,536 |     100 | [source][cr-qpack]                                       |
| Firefox           |   65,536 |      20 | [source][ff-qpack]                                       |

Libraries stop at static-only and browsers do not, which fits what each sends: a browser sends the same long cookies many times.

An encoder is a separate decision. curl does not accept a table but uses up to [4,096 octets][ng3-enc] of one that the server offers.

### What capacity 0 costs

[`qpack-cost.d`](./h3-experiments/qpack-cost.d) holds a static-only codec in D and drives nghttp3 1.18.0 with several capacities over the QPACK interop corpus and over a model of our largest user, `ci` asking a cache for 298 `narinfo` files. Octets per field section, with the encoder stream included:

| Corpus              | As text | Static only | 4,096, blocked 0 | 4,096, blocked 100 | 65,536, blocked 100 |
| ------------------- | ------: | ----------: | ---------------: | -----------------: | ------------------: |
| `narinfo` requests  |   136.0 |        69.9 |             40.9 |               40.0 |                40.0 |
| `narinfo` responses |   391.7 |       245.2 |            205.0 |              200.4 |               204.0 |
| Browser, requests   |   589.8 |       380.9 |            170.6 |              156.5 |               131.2 |
| Browser, responses  |   888.7 |       547.7 |            279.7 |              184.0 |               149.4 |
| NetBSD site         |   318.7 |       181.0 |            139.2 |               75.2 |                75.3 |

Conditions: acknowledgements reach the encoder eight sections late; nghttp3's default indexing strategy; the `narinfo` sets are synthetic; the decoder stream adds up to 3 octets the other way.

For 298 `narinfo` exchanges capacity 0 costs about 13 KB down and 9 KB up over the whole run, a handful of packets. For browser traffic it costs a factor of two to four. For HTTP APIs with long bearer tokens the browser rows are the closer model on the **request** side, and there the server's table decides, not ours. So the first extension worth having is a dynamic _encoder_, which needs no blocked-stream logic if it only references acknowledged entries.

### Memory and work

- **Static only:** no state per connection. Per request, the decoded section, bounded by the limit on header size.
- **Dynamic decoder:** the capacity, plus up to one unparsed instruction. An entry larger than the capacity is an error here, while in HPACK it empties the table ([§3.2.2][r9204-322]).
- **Decoder stream:** acknowledgements queue up if the peer grants no credit. nghttp3 keeps [16 KiB][ng3-limits] and stops accepting encoder instructions after 128 KiB without progress.
- **Encoder:** references per outstanding section. neqo tracks at most [1,000 streams][neqo-default].

Arithmetic goes wrong here too. neqo fixed an integer overflow of a relative index ([GHSA-6w86-wgwq-rgq8][neqo-adv]). ls-qpack's 2.6.3 lists "Protect ICI check against 32-bit overflow" and "Do not left shift by more than 63" ([change log][ls-log]).

### Sharing code with HPACK

Yes, with one parameter. The Huffman table and the integer format are those of RFC 7541. Two differences:

1. Integers "up to and including 62 bits long" must decode ([§4.1.1][r9204-411]). The cap of 30 bits that is right [for HPACK](./hpack.md#integers-and-indices) must be an argument.
2. Prefixes of 3 to 8 bits occur, and a string's Huffman flag can sit inside the octet and not at its top ([§4.1.2][r9204-412]).

The [three Huffman errors](./hpack.md#huffman-strings) are the same. ls-qpack made the same mistake as its sibling for HPACK: "Fast decoder: reject Huffman padding over 7 bits. (Spec compliance.)" ([2.6.3][ls-log]).

### Vectors

[qifs][qifs] (MIT) has five header lists, each also in an `-hq` form, encoded by several implementations with several capacities, blocked limits and acknowledgement modes, plus 12 damaged streams. 96 files under `encoded/qpack-06` use capacity 0 and suit a static-only decoder. The last commit is from January 2021. The set contains no rule-by-rule negative cases; the experiment adds 11.

nghttp3 is the stronger oracle. In the experiment both decoders received 300,000 mutated sections, 175,007 of them still valid. Verdict and fields never differed.

---

## Reaching HTTP/3

A client cannot learn from a TCP handshake that a server speaks HTTP/3. Three sources exist: the caller says so, an `Alt-Svc` header on an earlier response, or an HTTPS record in the DNS.

### Alt-Svc

`Alt-Svc: h3=":443"; ma=86400` says that the origin is also served at another endpoint. The rules that matter ([RFC 7838][r7838]):

- The certificate must be valid for the **origin's** name, not the alternative's ([§2.1][r7838-21]). SNI, `Host` and the URL the caller sees do not change.
- Fresh for 24 hours unless `ma` says otherwise. A new header replaces the whole set; `clear` empties it ([§3][r7838-3]).
- Forget entries on a network change unless `persist=1` ([§2.2][r7838-22]).
- 421 from an alternative "MUST remove the corresponding entry"; the request may be repeated whatever its method ([§6][r7838-6]).
- With a proxy configured, a client should not go around it to an alternative ([§2.4][r7838-24]).

**Security.** One response from an attacker who can speak for the origin for a moment is remembered for as long as `ma` allows ([§9.2][r7838-92]). **Privacy.** A unique alternative name or port per user works as a cookie, so the cache has to be cleared together with cookies: "any alternative service information MUST be removed when origin-specific data is cleared" ([§9.4][r7838-94]). A client library that writes such a cache to disk by default creates this problem for its users.

### HTTPS records

A record with `alpn="h3,h2"` ([RFC 9460][r9460]) gives the answer before the first connection. `code.dlang.org` publishes one. The mechanics are on the [name resolution page](./name-resolution.md#https-records). If both sources exist they must agree, and a client that uses an alternative looks up the record of the _alternative's_ name ([§9.3][r9460-93]). The record is a hint and not authentication; certificate checks stay the same.

### What clients do

| Client   | Source                                    | Delay before TCP starts                                                                                                                     | After a failure                                                                                                             |
| -------- | ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| curl     | option, Alt-Svc file, HTTPS record        | [200 ms][cu-het], or half of it if no packet has come back ([race][cu-race])                                                                | No memory of broken paths found                                                                                             |
| Chromium | Alt-Svc, HTTPS record                     | 0 if QUIC never worked on this network or broke recently; otherwise [1.5 × smoothed RTT, 300 ms if unknown][cr-delay], [at most 3 s][cr-3s] | Broken for [10 s][cr-feat], doubling up to 30 minutes ([backoff][cr-broken]), persisted                                     |
| Firefox  | Alt-Svc, HTTPS record                     | [100 ms][ff-backup]; [50 ms][ff-fast] if the record said `h3`. A newer racer is [on by default][ff-he] except on Android releases           | HTTP/3 [excluded][ff-exclude] for that connection entry                                                                     |
| .NET     | Version policy, Alt-Svc                   | **No race.** The request waits for QUIC                                                                                                     | The waiting request [fails][net-fail]; the authority is [blocked for 10 minutes][net-block]; 8 blocked ones disable Alt-Svc |
| quic-go  | The caller                                | No TCP at all                                                                                                                               | Error to the caller                                                                                                         |
| reqwest  | The caller, ["Only use HTTP/3"][rq-prior] | No TCP at all; [unstable feature][rq-h3]                                                                                                    | Error to the caller                                                                                                         |

Cache sizes: curl keeps [5,000 entries][cu-max], Chromium [500 servers and 200 broken ones][cr-entries]. .NET clamps `ma` to 30 days and drops entries without `persist` on a network change ([source][net-altsvc]).

### Happy Eyeballs, version 3

The [draft][hev3] (revision 06, November 27, 2026, not yet an RFC) puts QUIC into the same staggered race as addresses. For a client library these points matter:

- It assumes a preference for QUIC, because "QUIC only requires one packet to establish a secure connection" (§3).
- Endpoints are grouped by protocol before addresses are sorted, but clients "SHOULD avoid grouping and sorting separately in cases where their use of an application protocol or feature is non-critical" (§5.1).
- A preferred attempt that is still running when another wins MAY continue in the background (§6).
- Key shares, Initial packets and connection identifiers must not be reused between attempts.
- The hard lower bound between attempts is 10 ms, the recommended minimum 100 ms, the maximum 2 s.

The resolution delay and default attempt delay are on the [name resolution page](./name-resolution.md#happy-eyeballs).

### Measured: what a blocked UDP port costs

curl 8.22.0 against local servers, `--http3`, three cases:

| UDP port                                      | Result | Time         |
| --------------------------------------------- | ------ | ------------ |
| Open                                          | HTTP/3 | not compared |
| Closed, the kernel answers with an ICMP error | HTTP/2 | 2 to 4 ms    |
| Packets vanish                                | HTTP/2 | **1.00 s**   |

The 200 ms limit did not work in the third case. The trace showed why: at 100 ms the race recorded an earlier event as "a reply" from the QUIC side and did not start TCP. No timer was armed for 200 ms. The QUIC retransmission timer woke the loop at one second, and only then did curl notice that the limit had passed. In 8.22.0 the function returns [without arming a timer][cu-race822]; the current tree does it, under the comment ["set the effective hard timeout again"][cu-race].

The lesson for our racer: each deadline is a timer it arms itself, no other component's wake-up counts, and the case "packets vanish" is a test under virtual time.

### A race is mostly unnecessary

If HTTP/3 is discovered through Alt-Svc, a working TCP connection already exists, since the header came over it. Use it for the current requests, connect QUIC in the background and move **new** requests over when its handshake completes. A blocked UDP port then costs nothing but a few packets. None of the client libraries read here was seen to do this, although Happy Eyeballs v3 allows it. Only the first contact with an HTTPS record or a remembered entry needs a race.

This also shows the limit of Alt-Svc for command-line programs. A tool that runs for two seconds and keeps no cache on disk will do nearly all its work over HTTP/2.

---

## What can wait

| Feature                              | What it is                                                                                                                                                       | Verdict                                                                                                        |
| ------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| 0-RTT ([RFC 8470][r8470])            | Safe methods only; 425 must lead to a repeat outside early data; the remembered `SETTINGS` apply. Automatic retry can itself duplicate a request ([§4][r8470-4]) | Later, per request, as quic-go does with [`GET_0RTT`][qg-0rtt]. The transport must report the early-data state |
| Priorities ([RFC 9218][r9218])       | `Priority: u=3, i` as a header field; `PRIORITY_UPDATE` on the control stream to change it later                                                                 | The header is an ordinary field and works at once. The frame when somebody needs it; a server must tolerate it |
| Datagrams ([RFC 9297][r9297])        | Unreliable messages bound to a request, `SETTINGS_H3_DATAGRAM`                                                                                                   | No user today. quiche's Tokio layer had an unbounded map of flows ([CVE-2026-12708][q-cve-dgram])              |
| Extended CONNECT ([RFC 9220][r9220]) | WebSocket and similar over a request stream, `SETTINGS_ENABLE_CONNECT_PROTOCOL`                                                                                  | With WebSocket, and then for [HTTP/2](./concepts.md#upgrade-and-connect) and HTTP/3 together                   |
| Server push                          | Off until a client sends `MAX_PUSH_ID`                                                                                                                           | Never. h3spec tests that a server refuses it from a client                                                     |
| Dynamic QPACK decoder                | See [above](#what-capacity-0-costs)                                                                                                                              | After a measurement with a real workload                                                                       |

---

## Implementations of the HTTP layer

| Library                       | Shape                                                                                                   | Lines                              | Limits worth copying or avoiding                                                                        |
| ----------------------------- | ------------------------------------------------------------------------------------------------------- | ---------------------------------- | ------------------------------------------------------------------------------------------------------- |
| [nghttp3][nghttp3], C         | [Sans-I/O](./concepts.md#sans-io); the caller moves stream data in and out; callbacks; custom allocator | 25,450                             | Name [256, value 65,536][ng3-limits]; "glitch" limiter; keeps sent data until [acknowledged][ng3-acked] |
| [ls-qpack][lsqpack], C        | QPACK only                                                                                              | 6,356                              | Needs the caller to hold blocked sections                                                               |
| [quiche `h3`][quiche], Rust   | `poll()` returns one event at a time, on quiche's own transport                                         | about 15,300 with tests            | [32 KiB][q-section] decoded section; allocation by declared length fixed in 0.29.3                      |
| [h3][h3rs], Rust              | Async, generic over a QUIC [trait set][h3-traits] of seven traits; quotes the RFC beside the code       | 16,845 with tests                  | Default section size is [unlimited][h3-config]; README: "still very experimental"                       |
| [quic-go `http3`][quicgo], Go | Blocking streams, implements `http.RoundTripper`                                                        | 5,982                              | Response head [10 MB, 5 interim responses][qg-0rtt], `SETTINGS` [8 KiB][qg-set]                         |
| [msh3][msh3], C++             | Thin layer over MsQuic and ls-qpack, callbacks                                                          | about 2,700                        | Last commit September 2025                                                                              |
| .NET                          | Two classes over MsQuic, async streams                                                                  | 2,599                              | Head limit from the handler's settings                                                                  |
| [neqo][neqo], Rust            | Sans-I/O, used by Firefox                                                                               | about 25,300, with QPACK and tests | 65,536 octets of table                                                                                  |

Advisories that changed code, besides those named above: nginx's HTTP/3 module has twelve entries on [nginx's list][ngx-sec] between 2024 and 2026, among them request body injection (CVE-2026-95101) and two uses after free (CVE-2026-141135, CVE-2026-121810). GitHub lists no published advisory for nghttp3, ls-qpack, h3 or msh3. That is the absence of a report and not evidence of safety.

The pattern matches that of [HTTP/2](./security.md): decoded size against encoded size, allocation by declared length, state of finished streams, and conversion to another version.

Two shapes are useful for us. nghttp3 proves that the layer can be free of I/O and of its own QUIC. h3 proves that one small interface can cover several QUIC stacks.

---

## Does HTTP/3 pay?

### Speed

| Study                                         | Conditions                                                                     | Result                                                                                                                                                    |
| --------------------------------------------- | ------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [Zhang et al.][zhang], WWW 2024               | 1 GB download, 1 Gbit/s Ethernet, OpenLiteSpeed, CUBIC, Ubuntu 18.04           | Equal below about 600 Mbit/s with curl. Above: up to 15.7% slower with curl, 45.2% slower in Chrome. 231,000 packet receives in the kernel against 15,000 |
| [Mukherjee et al.][gatech], ANRW 2025         | One connection, 25 Gbit/s NICs, GSO on, AES-128                                | The two fastest of the QUIC stacks tested reach 58% and 53% of TLS over TCP. Encryption per packet caps the rate                                          |
| [Fastly][fastly], quicly, 2020                | Sender limited to one core, AES-128-GCM; reference 466 Mbit/s for TLS over TCP | 196 Mbit/s untouched; 464 Mbit/s after fewer acknowledgements, GSO and larger packets                                                                     |
| [Trevisan et al.][trevisan], 2021             | 14,707 sites, 2.6 million visits, emulated latency, loss and bandwidth         | Faster with high latency or low bandwidth. "We do not testify performance benefits of HTTP/3 in scenarios with high packet loss"                          |
| [Liu et al.][wustl], arXiv 2024, revised 2025 | 10 Mbit/s, 20 concurrent streams, loss up to 12%                               | Similar up to moderate loss; far better beyond 8%: 21.0 s against 113.4 s at 12%                                                                          |

The two loss studies do not contradict each other. Pages with few objects per connection gain little from independent streams, and 20 parallel downloads through heavy loss gain much. None of these rows is about small API exchanges on a good network, which is what our programs do. There the gain is one round trip on a new connection, and nothing on a warm one.

The cost lies in system calls and per-packet encryption, so an HTTP/3 client needs segmentation offload in both directions from the start; see [UDP I/O](./udp-io.md).

### Reach

- Cloudflare, 2025: HTTP/2 50%, HTTP/1.x 29%, HTTP/3 21% of requests, "largely unchanged from 2024" ([Radar][radar]). No figure for 2026 was found in the text of the newer report.
- W3Techs: 42.2% of websites in December 2026 ([survey][w3t]).
- Meta: an engineer reports HTTP/3 at "just shy of 90%" of egress, where one company owns both ends ([IETF list][meta]).
- UDP blocked: 3% to 5% of networks in the studies that [RFC 9308 §2][r9308] cites, dated 2016. The same Meta post says "low single digit percentages globally" of connection attempts.

### What our programs would reach

A plain `GET` over TCP to the hosts of the [programs that would use the client](./sparkles-baseline.md#programs-that-would-use-the-client), December 30, 2026:

| Host                                                                                                                | `Alt-Svc` with `h3` | HTTPS record             |
| ------------------------------------------------------------------------------------------------------------------- | ------------------- | ------------------------ |
| `api.github.com`, `github.com`, `raw.githubusercontent.com`, `codeload.github.com`, `objects.githubusercontent.com` | no                  |                          |
| `cache.nixos.org`, two `cachix.org` hosts, this project's own cache                                                 | no                  | the last: `alpn="h2"`    |
| `www.unicode.org`                                                                                                   | no                  | `alpn="h2"`              |
| `gitlab.com`, `buildkite.com`                                                                                       | no                  |                          |
| `code.dlang.org`                                                                                                    | yes, 24 h           | `alpn="h3,h2"`, with ECH |
| `oauth2`, `androidpublisher` and `www.googleapis.com`                                                               | yes, 30 days        |                          |

An advertisement was checked, not a connection: no UDP packet was sent to these hosts.

**Conclusion.** For the present programs HTTP/3 brings nothing that HTTP/2 does not. The reasons to build it are the server, mobile and lossy links, and completeness. This supports the order already chosen: 1.1 and 2 first, 3 behind the same interface.

---

## Conformance and tests

| Tool                           | Tests                                 | Needs                                                    | What it proves for a client                                                                                     |
| ------------------------------ | ------------------------------------- | -------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| [quic-interop-runner][interop] | Client and server, 18 implementations | Docker, Wireshark 4.5 or newer; a kernel module for IPv6 | Transport interoperability. One case, [`http3`][interop-h3], reaches this layer: "An H3 transaction succeeded." |
| [h3spec][h3spec]               | Servers only                          | One binary; no root, no container                        | Nothing directly. 44 transport and about 40 HTTP/3 and QPACK [cases][h3spec-h3], a good checklist to mirror     |
| [h3i][h3i], part of quiche     | Servers                               | Rust                                                     | A client that "can bend RFC rules". No counterpart that plays the server                                        |
| [qifs][qifs]                   | QPACK decoder                         | Files                                                    | Compression, not refusal                                                                                        |
| nghttp3 in process             | QPACK, later framing                  | A library that is already in our shell                   | Equal verdicts on arbitrary input                                                                               |
| curl, Caddy, nginx, H2O        | A whole exchange                      | Unprivileged processes on loopback                       | That a request works. Little about errors                                                                       |
| Fuzz corpora                   | Parsers                               | Files                                                    | quiche [486 QPACK inputs][q-corpus]; neqo [1,089 frame, 139 settings and 15 QPACK inputs][neqo-corpus]          |

h2spec has no successor that covers HTTP/3 from both sides, and no free suite that attacks an HTTP/3 **client** was found. The search turned up one commercial fuzzer, Defensics. The gap is the same as for [HTTP/1.1 and HTTP/2 clients](./conformance-suites.md#what-we-have-to-write), and the answer is too: a scripted peer in D. Because the engine sees streams and not packets, that peer needs no QUIC. It is a list of (stream, octets, end) steps, delivered in any order and any split.

**qlog** is a log format for exactly these events. Its main schema and the QUIC and HTTP/3 event definitions are drafts, all at revision 16 of December 15, 2026 ([repository][qlog]); none is an RFC. ngtcp2 still writes version 0.3. [qvis][qvis] draws the files in a browser. Emit qlog behind a template hook and expect the names to change.

### A local exchange

Everything below comes from nixpkgs and ran without root. curl in the development shell has HTTP/3.

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost -keyout key.pem -out cert.pem
mkdir root && echo hello > root/index.html
cat > Caddyfile <<'CONF'
{
    admin off
    auto_https off
    skip_install_trust
}
https://localhost:46287 {
    bind 127.0.0.1
    tls cert.pem key.pem
    root * root
    file_server
}
CONF
XDG_DATA_HOME=$PWD/xdg nix run nixpkgs#caddy -- run --config Caddyfile --adapter caddyfile &

w='%{http_version} %{response_code} %{time_total}\n'
curl -sS --cacert cert.pem --http3-only -o /dev/null -w "$w" https://localhost:46287/
# Alt-Svc: the first request uses HTTP/2, the second HTTP/3
curl -sS --cacert cert.pem --alt-svc cache.txt -o /dev/null -w "$w" https://localhost:46287/
curl -sS --cacert cert.pem --alt-svc cache.txt -o /dev/null -w "$w" https://localhost:46287/
```

The first command printed version 3 and status 200, against Caddy 2.11.2 and 2.11.7, nginx 1.31.8 and H2O 2.3.0. A file of 1 MiB arrived unchanged from each. The pair printed 2 and then 3. nginx needs `listen 127.0.0.1:PORT quic reuseport;` beside the TCP listener and an `add_header Alt-Svc` of its own.

Capturing on an interface needs privileges; relaying does not. A UDP relay of 20 lines between curl and nginx that writes what it forwards as a `pcap` file, together with `SSLKEYLOGFILE`, was enough for `tshark -r h3.pcap -o tls.keylog_file:keys -Y http3` to show the settings and requests of both sides. `QLOGDIR` makes curl write a qlog file as well.

---

## Strengths

- Loss on one stream does not stop the others.
- The HTTP layer has fewer rules than HTTP/2: no windows, no `CONTINUATION`, no acknowledged settings, no priority tree.
- Rejection is explicit. `H3_REQUEST_REJECTED` and `GOAWAY` give firm retry evidence.
- Static-only QPACK is fully conforming, so the first version is small.

## Weaknesses

- Every program still needs HTTP/1.1 and HTTP/2, because some networks drop UDP.
- Higher cost per octet on fast links, in all published measurements.
- Discovery takes a request over TCP or a DNS record that `getaddrinfo` does not return.
- A dead path shows up as silence.
- No public tests for clients.

---

## Recommended layering

```text
semantics      request, response, fields, body length, validation, retry evidence
pool           one per loop; key → { h1 | h2 | h3 connection }; stream slots; alternatives and broken paths
engines        h1 engine        h2 engine + HPACK        h3 engine + QPACK        (no I/O, no clock)
transport      event-horizon byte stream + sparkles:tls  │  QUIC engine: packets in and out, deadlines
I/O            TCP                                       │  UDP with GSO and GRO
```

The h3 engine never sees a packet, a socket or TLS. It asks the [QUIC engine](./quic.md) for this and nothing else:

| Operation                                            | Why the h3 engine needs it                                                      |
| ---------------------------------------------------- | ------------------------------------------------------------------------------- |
| Open a stream, or learn that there is no credit      | Waiting for a slot belongs to the pool, not to the engine                       |
| Readable octets of a stream as a slice; `consume(n)` | Credit is returned on `consume`, so a body that is not read holds the peer back |
| Write segments, optional end                         | Head and body together                                                          |
| Acknowledged up to offset _n_                        | See below                                                                       |
| Reset, stop reading, both with a code                | Cancellation and refusal                                                        |
| Peer's reset or stop, with its code                  | Retry evidence                                                                  |
| Close the connection with a code                     | Connection errors                                                               |
| Handshake state, early-data state, idle timeout      | Pool decisions, 425, stale connections                                          |

**The send side breaks an assumption.** On TCP, a request body slice is free as soon as the kernel has accepted it. In QUIC the sender may have to retransmit it, so it stays pinned until it is **acknowledged**. nghttp3 has a [callback][ng3-acked] for this. The rule "a body slice is valid until the next read" survives for receiving. For sending, either the QUIC engine copies into a bounded buffer per stream, which is the simple first version, or the body source is told when a range is released. The interface has to carry that release from the first day, for HTTP/1.1 with zero-copy sends as well.

### Decisions

| Decision                     | Choice                                                                                                                                   | Trade-off                                                             |
| ---------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------- |
| QPACK                        | Static only; capacity 0, blocked 0; no QPACK streams of our own                                                                          | 45 octets per small response; revisit with real traffic               |
| Limits                       | The decoded-size and field-count [limits](./security.md#limits-and-defaults) of the other versions, checked per field, trailers included | A response larger than the limit fails its stream, not the connection |
| Declared lengths             | Never a reason to allocate                                                                                                               | None                                                                  |
| Unknown frames and streams   | Skipped, charged to the budget, no state kept                                                                                            | Very chatty extension traffic could exhaust the budget                |
| Peer's unidirectional credit | 3 streams plus a few for reserved types; small windows                                                                                   | Same as curl's [3][cu-win]; a server that greases needs one more      |
| Discovery                    | Alt-Svc in memory, bounded, same host only by default; persistence only through a store that the caller supplies                         | Short-lived programs see HTTP/2                                       |
| Racing                       | Background connect if a TCP connection exists; otherwise TCP after 250 ms, or at once if QUIC never worked or broke lately               | A little wasted traffic                                               |
| Broken paths                 | Remember 10 s, doubling to 30 min, in memory, reset on network change                                                                    | Chromium's constants                                                  |
| 421 from an alternative      | Drop the entry, repeat once at the origin                                                                                                |                                                                       |
| Interface to QUIC            | Compile-time interface, as in h3                                                                                                         | Two QUIC engines can be compared in the same tests                    |

State per connection without requests: two or three control-stream parsers, the peer's settings, the `GOAWAY` value and the budget. That is a few hundred octets beside the QUIC engine's own state, so the memory bound of an HTTP/3 connection is set by [QUIC](./quic.md) and by _streams × (header limit + stream window)_.

### Order of delivery

1. **Shared parts, during the HTTP/2 work.** Huffman and integers with the cap as a parameter, pseudo-header validation, `processed`, 64-bit stream identifiers, release of sent ranges.
2. **Static QPACK** with nghttp3 as the oracle, the 96 qifs files, and the refusal cases. The experiment is most of it.
3. **The h3 client engine over scripted streams.** No QUIC needed. Every split, every order, the h3spec list turned round into "hostile server" cases.
4. **Binding to the QUIC engine**, tested against nginx, Caddy and H2O on loopback and under loss in virtual time.
5. **Opt-in for callers** ("this host speaks HTTP/3"), no discovery. This is where measuring against HTTP/2 becomes possible.
6. **Alt-Svc, background connect, broken-path memory.** Default on only if step 5 shows no loss for our programs.
7. **HTTPS records**, together with ECH, when the resolver can deliver them.
8. **The server half** and an `Alt-Svc` header for `apps/http-server`. h3spec runs here, without root.
9. **As needed:** dynamic encoder, `PRIORITY_UPDATE`, 0-RTT, extended CONNECT, datagrams, dynamic decoder.

Steps 1 to 3 do not depend on which QUIC engine is chosen.

---

## Open questions

1. **Same-host alternatives only?** Recommended as the default: it removes the tracking channel through names and most of the persistence attack. Some operators point to another host; those would need an option.
2. **Is `h3` on by default in the first release that has it?** Recommended: no, not before step 5 has numbers for our own programs.
3. **How does a blocking one-shot program profit?** Only through HTTPS records or a store on disk. Recommended: neither before a program asks for it.

## Not verified

- HTTP/3 connections to any remote host; only advertisements were read.
- h3spec and quic-interop-runner were read, not run. h3spec 0.1.12 is packaged in nixpkgs.
- The qifs `encoded` files were not decoded with our codec; its evidence is the comparison with nghttp3 over the raw lists.
- That curl has no memory of broken HTTP/3 paths: a search found none, which is not proof.
- Firefox's behaviour after a failure in detail, and how its new racer treats QUIC.
- The share of HTTP/3 in 2026, and any fresh measurement of blocked UDP.
- curl's 1.0 s fallback on systems other than this Linux host.

---

## Sources

- **Standards:** the RFCs in the table, [RFC 9220][r9220], [RFC 9308][r9308], and [Happy Eyeballs v3][hev3] at revision 06.
- **Source trees:** nghttp3 `c0d7439c`, ls-qpack `a80aaa1a`, quiche `39247d72`, h3 `059daa97`, quic-go `20b2c26e`, msh3 `92f23c72`, neqo `13a1df0d`, aioquic `c8b052be`, curl `eae1026b` and release 8.22.0, reqwest `eb60d768`, .NET `9835d335`, ASP.NET Core `f7aa657f`, Chromium `f961a7e5`, Google QUICHE `6ecfd351`, Firefox `e98bc733`, nginx `bf52e2ad`, HAProxy `a70b65ad`, LSQUIC `c2cec6d1`.
- **Measurements by others:** linked in the tables.
- **Own runs:** NixOS, Linux 6.18, December 30 and 31, 2026; curl 8.22.0 with ngtcp2 and nghttp3 1.18.0.

<!-- References -->

[r9114]: https://www.rfc-editor.org/rfc/rfc9114
[r9114-41]: https://www.rfc-editor.org/rfc/rfc9114#section-4.1
[r9114-411]: https://www.rfc-editor.org/rfc/rfc9114#section-4.1.1
[r9114-412]: https://www.rfc-editor.org/rfc/rfc9114#section-4.1.2
[r9114-422]: https://www.rfc-editor.org/rfc/rfc9114#section-4.2.2
[r9114-45]: https://www.rfc-editor.org/rfc/rfc9114#section-4.5
[r9114-46]: https://www.rfc-editor.org/rfc/rfc9114#section-4.6
[r9114-52]: https://www.rfc-editor.org/rfc/rfc9114#section-5.2
[r9114-61]: https://www.rfc-editor.org/rfc/rfc9114#section-6.1
[r9114-62]: https://www.rfc-editor.org/rfc/rfc9114#section-6.2
[r9114-621]: https://www.rfc-editor.org/rfc/rfc9114#section-6.2.1
[r9114-623]: https://www.rfc-editor.org/rfc/rfc9114#section-6.2.3
[r9114-71]: https://www.rfc-editor.org/rfc/rfc9114#section-7.1
[r9114-7241]: https://www.rfc-editor.org/rfc/rfc9114#section-7.2.4.1
[r9114-7242]: https://www.rfc-editor.org/rfc/rfc9114#section-7.2.4.2
[r9114-728]: https://www.rfc-editor.org/rfc/rfc9114#section-7.2.8
[r9114-81]: https://www.rfc-editor.org/rfc/rfc9114#section-8.1
[r9204]: https://www.rfc-editor.org/rfc/rfc9204
[r9204-221]: https://www.rfc-editor.org/rfc/rfc9204#section-2.2.1
[r9204-322]: https://www.rfc-editor.org/rfc/rfc9204#section-3.2.2
[r9204-323]: https://www.rfc-editor.org/rfc/rfc9204#section-3.2.3
[r9204-411]: https://www.rfc-editor.org/rfc/rfc9204#section-4.1.1
[r9204-412]: https://www.rfc-editor.org/rfc/rfc9204#section-4.1.2
[r9204-42]: https://www.rfc-editor.org/rfc/rfc9204#section-4.2
[r7838]: https://www.rfc-editor.org/rfc/rfc7838
[r7838-21]: https://www.rfc-editor.org/rfc/rfc7838#section-2.1
[r7838-22]: https://www.rfc-editor.org/rfc/rfc7838#section-2.2
[r7838-24]: https://www.rfc-editor.org/rfc/rfc7838#section-2.4
[r7838-3]: https://www.rfc-editor.org/rfc/rfc7838#section-3
[r7838-6]: https://www.rfc-editor.org/rfc/rfc7838#section-6
[r7838-92]: https://www.rfc-editor.org/rfc/rfc7838#section-9.2
[r7838-94]: https://www.rfc-editor.org/rfc/rfc7838#section-9.4
[r9460]: https://www.rfc-editor.org/rfc/rfc9460
[r9460-93]: https://www.rfc-editor.org/rfc/rfc9460#section-9.3
[r8470]: https://www.rfc-editor.org/rfc/rfc8470
[r8470-4]: https://www.rfc-editor.org/rfc/rfc8470#section-4
[r9218]: https://www.rfc-editor.org/rfc/rfc9218
[r9220]: https://www.rfc-editor.org/rfc/rfc9220
[r9297]: https://www.rfc-editor.org/rfc/rfc9297
[r9308]: https://www.rfc-editor.org/rfc/rfc9308#section-2
[hev3]: https://www.ietf.org/archive/id/draft-ietf-happy-happyeyeballs-v3-06.txt
[nghttp3]: https://github.com/ngtcp2/nghttp3/tree/c0d7439ca857c5b15ca8fd4ecd5699e378d89c0a
[ng3-default]: https://github.com/ngtcp2/nghttp3/blob/c0d7439ca857c5b15ca8fd4ecd5699e378d89c0a/lib/nghttp3_settings.c#L37-L57
[ng3-enc]: https://github.com/ngtcp2/nghttp3/blob/c0d7439ca857c5b15ca8fd4ecd5699e378d89c0a/lib/nghttp3_settings.c#L35
[ng3-limits]: https://github.com/ngtcp2/nghttp3/blob/c0d7439ca857c5b15ca8fd4ecd5699e378d89c0a/lib/nghttp3_qpack.h#L46-L61
[ng3-glitch]: https://github.com/ngtcp2/nghttp3/blob/c0d7439ca857c5b15ca8fd4ecd5699e378d89c0a/lib/nghttp3_settings.h#L34-L39
[ng3-acked]: https://github.com/ngtcp2/nghttp3/blob/c0d7439ca857c5b15ca8fd4ecd5699e378d89c0a/lib/includes/nghttp3/nghttp3.h#L1971-L1981
[lsqpack]: https://github.com/litespeedtech/ls-qpack/tree/a80aaa1a0292c1bc6c47259b29828a3cf1e67120
[ls-log]: https://github.com/litespeedtech/ls-qpack/blob/a80aaa1a0292c1bc6c47259b29828a3cf1e67120/CHANGELOG
[msh3]: https://github.com/nibanks/msh3/tree/92f23c72b50b0714d7cd39850e7b97e8ed1129e1
[quiche]: https://github.com/cloudflare/quiche/tree/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/h3
[q-section]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/h3/mod.rs#L344-L347
[q-dyn]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/quiche/src/h3/qpack/dynamic_table.rs#L27-L31
[q-corpus]: https://github.com/cloudflare/quiche/tree/39247d722b59b470723cc4dad51ed2bad9f63d46/fuzz/corpus/qpack_decode
[h3i]: https://github.com/cloudflare/quiche/blob/39247d722b59b470723cc4dad51ed2bad9f63d46/h3i/README.md
[q-cve-alloc]: https://github.com/cloudflare/quiche/security/advisories/GHSA-4fgf-9xrr-88gf
[q-cve-dgram]: https://github.com/cloudflare/quiche/security/advisories/GHSA-wcm9-jv39-r963
[h3rs]: https://github.com/hyperium/h3/tree/059daa9706a43fed7d2d940b5c64403d0a19eb03
[h3-traits]: https://github.com/hyperium/h3/blob/059daa9706a43fed7d2d940b5c64403d0a19eb03/h3/src/quic.rs#L135-L256
[h3-config]: https://github.com/hyperium/h3/blob/059daa9706a43fed7d2d940b5c64403d0a19eb03/h3/src/config.rs#L141-L151
[h3-stateless]: https://github.com/hyperium/h3/blob/059daa9706a43fed7d2d940b5c64403d0a19eb03/h3/src/connection.rs#L987-L992
[quicgo]: https://github.com/quic-go/quic-go/tree/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/http3
[qg-qpack]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/http3/conn.go#L261-L272
[qg-0rtt]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/http3/client.go#L20-L46
[qg-set]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/http3/frames.go#L236
[qg-retry]: https://github.com/quic-go/quic-go/blob/20b2c26ef963cc62b02d19e9b4dd4b1169610ff2/http3/transport.go#L279-L306
[qg-cve1]: https://github.com/quic-go/quic-go/security/advisories/GHSA-g754-hx8w-x2g6
[qg-cve2]: https://github.com/quic-go/quic-go/security/advisories/GHSA-vvgj-x9jq-8cj9
[neqo]: https://github.com/mozilla/neqo/tree/13a1df0d653c807d11c7f6148ac13225550a4e5f
[neqo-default]: https://github.com/mozilla/neqo/blob/13a1df0d653c807d11c7f6148ac13225550a4e5f/neqo-qpack/src/lib.rs#L49-L59
[neqo-corpus]: https://github.com/mozilla/neqo/tree/13a1df0d653c807d11c7f6148ac13225550a4e5f/fuzz/corpus
[neqo-adv]: https://github.com/mozilla/neqo/security/advisories/GHSA-6w86-wgwq-rgq8
[aioquic]: https://github.com/aiortc/aioquic/tree/c8b052be2f903df39194a06ed8e0f5e73773f999
[aio-default]: https://github.com/aiortc/aioquic/blob/c8b052be2f903df39194a06ed8e0f5e73773f999/src/aioquic/h3/connection.py#L500-L504
[aio-stream]: https://github.com/aiortc/aioquic/security/advisories/GHSA-jcfp-h9cf-vwp4
[aio-frame]: https://github.com/aiortc/aioquic/security/advisories/GHSA-9hhx-9x9j-wqhp
[ha-qpack]: https://github.com/haproxy/haproxy/blob/a70b65ade6dce414de684b04a53d1cff3920d320/src/h3.c#L137-L140
[ngx-cap]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v3/ngx_http_v3.h#L46
[ngx-blocked]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/v3/ngx_http_v3_module.c#L233-L236
[ngx-sec]: https://nginx.org/en/security_advisories.html
[ls-qpack-def]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/include/lsquic.h#L392-L395
[ks-table]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Http3Limits.cs#L13-L23
[net-settings]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/Http3Connection.cs#L518-L532
[net-fail]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http3.cs#L314-L344
[net-block]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http3.cs#L20-L27
[net-altsvc]: https://github.com/dotnet/runtime/blob/9835d335c987e335f31e3c6f12a4be79781b64c7/src/libraries/System.Net.Http/src/System/Net/Http/SocketsHttpHandler/ConnectionPool/HttpConnectionPool.Http3.cs#L650-L760
[cu-het]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/include/curl/curl.h#L979
[cu-race]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/cf-https-connect.c#L215-L252
[cu-race822]: https://github.com/curl/curl/blob/01346829096c61b372692f6dc43ffa778c6caccd/lib/cf-https-connect.c#L238-L272
[cu-max]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/altsvc.h#L33-L34
[cu-win]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vquic/cf-ngtcp2-cmn.h#L72-L75
[cu-refused]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vquic/cf-ngtcp2.c#L540-L553
[rq-prior]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/async_impl/client.rs#L1639-L1645
[rq-h3]: https://github.com/seanmonstar/reqwest/blob/eb60d768112eb575dc3717c9d477bea85056c6ac/src/async_impl/client.rs#L2747-L2755
[cr-qpack]: https://github.com/google/quiche/blob/6ecfd351117c1413440e447fb0cf07d48c9e4bc3/quiche/quic/core/http/http_constants.h#L57-L69
[cr-delay]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/quic/quic_session_pool.cc#L1797-L1836
[cr-3s]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/http/http_stream_factory_job_controller.cc#L139-L141
[cr-feat]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/base/features.cc#L1168-L1193
[cr-broken]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/http/broken_alternative_services.cc#L22-L71
[cr-entries]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/http/http_server_properties.h#L82-L99
[ff-qpack]: https://github.com/mozilla-firefox/firefox/blob/e98bc733c15b7b6ca977d39f3c22e1f0e88676e5/modules/libpref/init/all.js#L1217-L1221
[ff-backup]: https://github.com/mozilla-firefox/firefox/blob/e98bc733c15b7b6ca977d39f3c22e1f0e88676e5/modules/libpref/init/StaticPrefList.yaml#L17497-L17502
[ff-fast]: https://github.com/mozilla-firefox/firefox/blob/e98bc733c15b7b6ca977d39f3c22e1f0e88676e5/modules/libpref/init/StaticPrefList.yaml#L17769-L17775
[ff-he]: https://github.com/mozilla-firefox/firefox/blob/e98bc733c15b7b6ca977d39f3c22e1f0e88676e5/modules/libpref/init/StaticPrefList.yaml#L18035-L18042
[ff-exclude]: https://github.com/mozilla-firefox/firefox/blob/e98bc733c15b7b6ca977d39f3c22e1f0e88676e5/netwerk/protocol/http/nsHttpConnectionMgr.cpp#L4197-L4207
[zhang]: https://arxiv.org/html/2310.09423v2
[gatech]: https://doi.org/10.1145/3744200.3744780
[fastly]: https://www.fastly.com/blog/measuring-quic-vs-tcp-computational-efficiency
[trevisan]: https://arxiv.org/abs/2102.12358v2
[wustl]: https://arxiv.org/abs/2409.16267v3
[radar]: https://blog.cloudflare.com/radar-2025-year-in-review/
[w3t]: https://w3techs.com/technologies/details/ce-http3
[meta]: https://mailarchive.ietf.org/arch/msg/quic/TiZmaZcDVgW1agEsucfiSko17Uc/
[interop]: https://github.com/quic-interop/quic-interop-runner/tree/1458e18e271c55dae8acc972ee54714296b60c8f
[interop-h3]: https://github.com/quic-interop/quic-interop-runner/blob/1458e18e271c55dae8acc972ee54714296b60c8f/testcases_quic.py#L467-L479
[h3spec]: https://github.com/kazu-yamamoto/h3spec/tree/45444f7cb9b4bbe7a9a7295144352ab16c3064ed
[h3spec-h3]: https://github.com/kazu-yamamoto/h3spec/blob/45444f7cb9b4bbe7a9a7295144352ab16c3064ed/HTTP3Error.hs
[qifs]: https://github.com/qpackers/qifs/tree/da52cd936b3e34dac7ac12aa8066fc57676af106
[qlog]: https://github.com/quicwg/qlog/tree/1980ac7318da3a947f3a4f7362574a408b7d236e
[qvis]: https://github.com/quiclog/qvis/tree/3db6acf239a1ab668afe67ea5cf84e6efbd35810
