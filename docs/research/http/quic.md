# QUIC transport

What a QUIC v1 and v2 endpoint must decide, remember and bound, written for somebody about to implement the client half in D without I/O, without a garbage collector and without allocating per packet.

| Field            | Value                                                                                                                                                                                                                                                                                                                  |
| ---------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Question         | What the transport under HTTP/3 has to do, what a client-only first version may leave out, and what shape the engine should have                                                                                                                                                                                       |
| Normative text   | [RFC 8999][r8999] (invariants), [9000][r9000] (transport), [9001][r9001] (TLS), [9002][r9002] (recovery), [9221][r9221] (datagrams), [9287][r9287] (QUIC bit), [9368][r9368] (version negotiation), [9369][r9369] (version 2), [8899][r8899] (packet size discovery), [9406][r9406] (HyStart++), [9438][r9438] (CUBIC) |
| Newer, confirmed | [RFC 9743][r9743] (specifying congestion controllers), [9846][r9846] (TLS 1.3, replaces 8446), [9959][r9959] (Careful Resume, May 2026), [10055][r10055] (ECN on common platforms, October 2026), [10069][r10069] (multipath, November 2026)                                                                           |
| Still drafts     | [BBR][bbr] (`-07`, active, experimental); [acknowledgement frequency][ackfreq] (`-14`, expired August 2026)                                                                                                                                                                                                            |
| Experiments      | [`tls-handshake.d`][x-hs], [`packet-protection.d`][x-pp], [`openssl-interop.d`][x-io]; run each with `ci run <file>`                                                                                                                                                                                                   |
| Libraries run    | OpenSSL 3.5.9, AWS-LC 5.12.0                                                                                                                                                                                                                                                                                           |
| Companion pages  | [QUIC implementations](./quic-implementations.md), [sans-I/O cores](./sans-io.md), [TLS](./tls.md), [kernel I/O](./kernel-io.md), [security](./security.md)                                                                                                                                                            |

**Last reviewed:** December 31, 2026

---

## Overview

### The answer in short

1. **One D engine can own QUIC, with TLS over memory, on both libraries.** The experiment drives OpenSSL 3.5.9 through `SSL_set_quic_tls_cbs` and AWS-LC 5.12.0 through `SSL_QUIC_METHOD`, as client and as server, with full, resumed and 0-RTT handshakes, from one state machine. The same engine completes handshakes with OpenSSL's own QUIC client and server.
2. **Packet protection is cheap and does not allocate.** Sealing a 1,200-octet packet with AES-128-GCM, header included, takes about 0.21 µs on OpenSSL and 0.18 µs on AWS-LC. Whole stacks measured by others need about 2 µs per packet ([figures](./quic-implementations.md#cpu-cost-from-published-sources)). Effort belongs in system calls and bookkeeping.
3. **Retransmit information, not packets.** Remember which ranges and which control values a packet carried. The bytes stay with the stream until acknowledged, which is a longer ownership than TCP needs.
4. **Every table the peer can grow needs a number and a reaction.** The published advisories are mostly one mistake repeated: a list whose length the peer chooses.
5. **For the first client, leave out migration, 0-RTT, version 2, CUBIC, BBR and packet size discovery.** Do not leave out path responses, connection ID retirement, key updates, Retry, stateless reset or a congestion controller.

### Terms

A **datagram** is one UDP payload. It carries one or more **packets**, and a packet carries **frames**. A packet number is never reused. Streams, [flow control](./concepts.md#flow-control) and the difference between [semantics and wire format](./concepts.md#semantics-versus-wire-format) mean the same as in HTTP/2, but each stream has its own offsets and is delivered on its own.

---

## Packets, spaces and keys

There are three packet number spaces and four sets of keys ([RFC 9000 §12.3][r9000-12.3]). Packet numbers, acknowledgements and loss state exist once per space. Congestion state and the round-trip estimate exist once per path.

| Space       | Keys      | Carries                                    | Keys available when                                                | Keys discarded when ([§4.9][r9001-4.9])                                  |
| ----------- | --------- | ------------------------------------------ | ------------------------------------------------------------------ | ------------------------------------------------------------------------ |
| Initial     | Initial   | `CRYPTO`, `ACK`, `PING`, `PADDING`, close  | at once; derived from the client's first destination connection ID | client: on sending its first Handshake packet; server: on processing one |
| Handshake   | Handshake | the same                                   | TLS yields them                                                    | the handshake is **confirmed**                                           |
| Application | 0-RTT     | client only; streams, no `ACK` or `CRYPTO` | TLS yields them from a ticket                                      | client: when it has 1-RTT keys; server: within 3 × PTO of a 1-RTT packet |
| Application | 1-RTT     | everything                                 | TLS yields them                                                    | replaced by key updates                                                  |

Decisions:

- **Complete is not confirmed.** TLS is complete when it has sent and verified a Finished. It is confirmed at the server when complete, and at the client when `HANDSHAKE_DONE` arrives ([§4.1.2][r9001-4.1.2]). Migration, key updates and discarding Handshake keys wait for confirmation. quic-go accepted a premature `HANDSHAKE_DONE` ([CVE-2025-59530][a-goquic-hd]).
- **Do not process 1-RTT packets before the handshake is complete,** although the server already has the keys ([§5.7][r9001-5.7]). Keep a few such packets or drop them. Dropping is always legal.
- **Remove protection first, then look for duplicates** ([§12.3][r9000-12.3]). The other order leaks header bits through timing.
- **Discarding a level discards everything about it:** sent records, bytes in flight, timers and `CRYPTO` buffers ([RFC 9002 §6.2.2][r9002-6.2.2]).

### Key phases

One bit in the short header says which generation protects the packet ([RFC 9001 §6][r9001-6]). The header protection key never changes. A receiver derives the next generation in advance, so that the time taken does not reveal an update, and tries it when the bit differs.

| State   | Event                                                              | Action                                                                                                 |
| ------- | ------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------ |
| settled | bit differs, number above current phase, next keys open the packet | promote read keys, update write keys before the next `ACK`, keep the old read keys for at most 3 × PTO |
| settled | bit differs, number below current phase                            | use the old keys if still held                                                                         |
| settled | AES-GCM: 2^23 packets sealed ([§6.6][r9001-6.6])                   | start an update if the current phase has been acknowledged; otherwise close                            |
| any     | peer updates twice without waiting for our acknowledgement         | close with `KEY_UPDATE_ERROR`                                                                          |
| any     | failed opens reach 2^52 (AES-GCM) or 2^36 (ChaCha20-Poly1305)      | close with `AEAD_LIMIT_REACHED`                                                                        |

At 1,200 octets, 2^23 packets are 9.4 GiB. A client that never starts an update must therefore close, or refuse to upload, beyond that. **Answering** an update is not optional.

### Versions

Version 2 differs from version 1 in four constants: the version number `0x6b3343cf`, the long-header type codes, the Initial salt and Retry keys, and the labels `quicv2 key`, `quicv2 iv`, `quicv2 hp`, `quicv2 ku` ([RFC 9369 §3][r9369-3]). Put them in a table indexed by version from the start. An endpoint that speaks version 2 must also send and check the `version_information` parameter ([§4][r9369-4]); that check, not the constants, is the work.

A client that knows only version 1 gives up on a Version Negotiation packet, unless it has already processed any other packet, or the list contains the version it chose; those two are discarded ([RFC 9000 §6.2][r9000-6.2]). msquic freed state on a late one ([CVE-2026-88236][a-ms-vn]).

---

## Handshake

TLS runs without its record layer ([RFC 9001 §4][r9001-4]). Its messages travel in `CRYPTO` frames, each level being an ordered stream with offsets of its own. TLS returns bytes to send per level, secrets per level and direction, and the peer's transport parameters.

### What the two libraries offer, measured

[`tls-handshake.d`][x-hs] is a client and a server over memory, with real packets, coalescing, acknowledgements and one stream in each direction. It has no loss recovery. Every claim is asserted.

| Question                                    | OpenSSL 3.5.9 [`SSL_set_quic_tls_cbs`][o-pod]             | AWS-LC 5.12.0 [`SSL_QUIC_METHOD`][aws-method]       |
| ------------------------------------------- | --------------------------------------------------------- | --------------------------------------------------- |
| Client and server, full and resumed         | yes                                                       | yes                                                 |
| 0-RTT accepted                              | yes                                                       | yes, if the [early data context][aws-early] matches |
| 0-RTT refused, request resent in 1-RTT      | yes, same connection                                      | yes, after `SSL_reset_early_data_reject`            |
| Same 0-RTT flight delivered three times     | read once, refused twice                                  | **read three times**                                |
| `CRYPTO` bytes handed over at a wrong level | **accepted**: the API has no level argument               | refused                                             |
| Input bytes                                 | borrowed until a release callback                         | copied                                              |
| Cipher suite reported with the secret       | no: ask `SSL_get_current_cipher`, or the ticket for 0-RTT | yes                                                 |
| Server yields 1-RTT write key               | in the first call, before the client's Finished           | the same                                            |

Cost of both ends together, in one process, with an ECDSA P-256 certificate. The host is a Ryzen 9 7940HX with other work on it.

| Handshake                            | Octets up / down | Datagrams up / down | OpenSSL: allocations client / server, time | AWS-LC: allocations client / server, time |
| ------------------------------------ | ---------------- | ------------------- | ------------------------------------------ | ----------------------------------------- |
| Full, default group (X25519MLKEM768) | 3,634 / 2,619 ¹  | 4 / 3               | 1,240 / 886, 0.61 ms                       | 319 / 156, 0.26 ms                        |
| Full, X25519                         | 2,434 / 1,431 ¹  | 3 / 2               | 1,178 / 849, 0.53–0.58 ms                  | 303 / 145, 0.20 ms                        |
| Resumed, X25519                      | 2,434 / 1,366 ¹  | 3 / 2               | 815 / 806, 0.31–0.32 ms                    | 126 / 136, 0.10 ms                        |
| Resumed with 0-RTT, X25519           | 2,434 / 1,361 ¹  | 3 / 2               | 916 / 905, 0.33–0.35 ms                    | 131 / 141, 0.10 ms                        |

¹ Octets with OpenSSL; AWS-LC differs only downwards, by up to about 400.

While a connection is open, the TLS object holds 8.5 KiB at the client on OpenSSL and 4.2 KiB on AWS-LC. The default post-quantum key share makes the ClientHello **two datagrams**, so the server's reassembly of Initial `CRYPTO` data is a normal path and not an edge case.

Traps that the adapter in [`quic_tls.d`][x-tls] works around:

1. **Check the level yourself on OpenSSL.** The documentation says that data ["is assumed to have been decrypted using the most recent read protection level"][o-pod]. The engine must compare the packet's level with the current read level, and must fail if bytes of the old level remain when read keys change. ngtcp2 does [the same][ng-ossl-level] and says why.
2. **Choose the role first.** On OpenSSL, `SSL_set_accept_state` must precede the callbacks. Setting the callbacks a second time [silently keeps the first ones][o-keep].
3. **OpenSSL keeps your pointer** to the transport parameters; AWS-LC copies them.
4. **Mark the connection shut down before `SSL_free`.** QUIC has no `close_notify`, and both libraries make a session unusable for resumption without it: the [silent failure](./tls.md#closing-silently-disables-resumption) already found for TLS.
5. **0-RTT at a server needs two checks by the caller.** With OpenSSL the caller must compare the transport parameters of the ticket with the new ones. AWS-LC compares a blob you supply and leaves replays to the caller: its header says that early data ["is replayable by a network attacker. Callers must account for this"][aws-replay].
6. **At a client, neither library checks** that a server that accepted 0-RTT kept its [remembered limits][r9000-7.4.1]. The engine compares them.

### Address validation and the amplification limit

A server may send at most three times what it received until the client's address is validated ([RFC 9000 §8.1][r9000-8.1]). Validated means: a Handshake packet was processed, or a valid token came with the Initial.

| Side   | Rule                                                                                                                                         |
| ------ | -------------------------------------------------------------------------------------------------------------------------------------------- |
| server | count all octets of datagrams attributed to the connection, processed or not; never send beyond 3 ×                                          |
| server | at the limit, disarm the PTO; when a datagram arrives, re-arm, and if the time has passed, fire at once ([RFC 9002 §6.2.2.1][r9002-6.2.2.1]) |
| client | pad every datagram that contains an Initial packet to 1,200 octets                                                                           |
| client | **keep the PTO armed with nothing in flight** until the server is known to have validated it; otherwise both sides wait for ever             |

The last row is the commonest way for a client that works on a perfect network to hang on a real one.

### Retry and tokens

A Retry is a server's stateless request to try again with a token. The client:

1. accepts at most one per attempt, and none after any other packet from the server;
2. checks the integrity tag, which is AES-128-GCM with public keys (tested against the RFC's vector in [`packet-protection.d`][x-pp]), and discards an empty token;
3. takes the new destination connection ID, derives new Initial keys, keeps its own source ID and does **not** reset its packet numbers;
4. repeats the token in every Initial;
5. at the end checks `original_destination_connection_id` and `retry_source_connection_id` in the transport parameters.

All of that is in [§17.2.5][r9000-17.2.5]. A long token is an attack on the client: it must fit in the Initial with the ClientHello. quinn panicked on one ([advisory][a-quinn-retry]), and quicly failed on a Retry that came late ([advisory][a-quicly-retry]). Tokens from `NEW_TOKEN` save a round trip on a later connection; the client may ignore them, and must not use a Retry's token twice.

---

## Connection states

| State       | Enters on                                                    | Sends                                         | Leaves on                                           |
| ----------- | ------------------------------------------------------------ | --------------------------------------------- | --------------------------------------------------- |
| handshaking | first Initial                                                | Initial, Handshake, 0-RTT; server also 1-RTT  | TLS complete; failure; handshake deadline           |
| established | TLS complete                                                 | everything; confirmed is a flag in this state | any row below                                       |
| closing     | we send `CONNECTION_CLOSE`                                   | the same close packet, at a falling rate      | 3 × PTO; a close from the peer moves it to draining |
| draining    | `CONNECTION_CLOSE` received, or a stateless reset recognised | nothing                                       | 3 × PTO                                             |
| gone        | idle timeout (silently), or the end of closing or draining   | —                                             | —                                                   |

- **Idle timeout** is the smaller of the two advertised values, but at least 3 × PTO. It restarts when a packet is processed, and on the first ack-eliciting packet sent since then ([§10.1][r9000-10.1]).
- **A client that closes its socket may skip closing and draining** ([§10.2][r9000-10.2]). With one socket per connection the state can go immediately. With a shared socket, keep a small record (connection IDs, the final packet, the end time) and free the rest.
- **Close before the handshake is confirmed must be sent at several levels,** because the peer may lack keys. An application error code becomes `APPLICATION_ERROR` in Initial and Handshake packets ([§10.2.3][r9000-10.2.3]).
- **Stateless reset:** when a datagram cannot be opened, compare its last 16 octets, in constant time, with the reset tokens of connection IDs **in use** ([§10.3.1][r9000-10.3.1]). Not with unused or retired ones. A token of all zeros must not match an empty slot, as it did in quicly ([CVE-2026-44434][a-quicly-zero]).

---

## Connection IDs and paths

Each side chooses the IDs that the other puts in its packets. An ID has a sequence number and a reset token.

| Event                           | Obligation                                                                                                                                    |
| ------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| `NEW_CONNECTION_ID`             | store it; if `Retire Prior To` rises, stop using and retire the older ones; more active IDs than our `active_connection_id_limit` is an error |
| duplicates                      | the same sequence number with another ID or token is an error                                                                                 |
| retirement not yet acknowledged | bounded: allow at least twice the active limit, then close ([§5.1.2][r9000-5.1.2])                                                            |
| `RETIRE_CONNECTION_ID`          | forget our ID, and supply a new one if the peer has too few                                                                                   |

A client with one socket per connection may choose a **zero-length** ID for itself. It then never issues IDs and never receives `RETIRE_CONNECTION_ID`, which removes half of the table. It still needs the other half: the server may replace its IDs at any time.

**Migration.** Only the client may migrate, only after confirmation, and only with an unused server ID ([§9][r9000-9]). A new path starts with a `PATH_CHALLENGE` of 8 unpredictable octets in a 1,200-octet datagram, has its own 3 × limit, and resets congestion and round-trip state unless only the port changed ([§9.4][r9000-9.4]). A client that never migrates still

- answers `PATH_CHALLENGE` with one `PATH_RESPONSE`, once, not repeated on loss ([§8.2.2][r9000-8.2.2]);
- discards packets from an unknown server address;
- sends `disable_active_migration` if it does not want the server's path to move, and ignores `preferred_address`.

A client behind an address translator changes its address without knowing. That is the server's problem to validate; the client only has to answer the challenge.

**Multipath** became a standard in November 2026 ([RFC 10069][r10069]). It gives each path its own packet number space, and the nonce gains a path ID. The only cost of keeping the door open is to index the application space by path instead of storing it in a fixed field.

---

## Streams and flow control

A stream ID's low two bits say who opened it and whether it has two directions. The states are those of [RFC 9000 §3][r9000-3]:

- **sending part:** ready → send → data sent (final offset fixed) → data received (everything acknowledged); a reset leads to reset sent → reset received;
- **receiving part:** receive → size known → data received → data read; or reset received → reset read.

Free a stream only when both parts are in a final state. A client must also remember which streams existed, but a counter per type is enough, since opening stream _n_ opens all lower ones.

**Credit** is absolute: a limit on the largest offset, per stream and summed over the connection. Rules that cost others an advisory:

1. Charge the connection by the growth of each stream's **largest offset**, not by octets that arrived. quicly's credit went wrong on that ([CVE-2026-44433][a-quicly-credit]).
2. Enforce both limits. OpenSSL's stack omitted the connection check and kept about 100 MiB where 768 KiB was allowed ([CVE-2026-75804][o-changes]).
3. When a stream ends by reset, charge up to its final size and return the credit. A final size that changes is `FINAL_SIZE_ERROR` ([§4.5][r9000-4.5]).
4. Check the stream **count** in every frame that names a stream, `MAX_STREAM_DATA` and `STOP_SENDING` included. In quinn one 13-octet frame opened 2^40 + 1 streams ([advisory][a-quinn-streams]).
5. Send new credit when half of the window has been consumed. A smaller step costs packets, a larger one stalls the sender.

`CRYPTO` data has **no** flow control. A receiver must be able to hold 4,096 octets out of order and may close beyond a limit of its own ([§7.5][r9000-7.5]). Implementations chose 16 KiB (quic-go, quinn) or 64 KiB (quiche, ngtcp2).

---

## Acknowledgements

Receiving side ([RFC 9000 §13.2][r9000-13.2]):

| Packet received                                     | Acknowledge                                                     |
| --------------------------------------------------- | --------------------------------------------------------------- |
| Initial or Handshake, ack-eliciting                 | at once                                                         |
| 1-RTT, ack-eliciting, in order                      | after the second one, or within `max_ack_delay` (default 25 ms) |
| 1-RTT, out of order, or leaving a gap, or marked CE | at once                                                         |
| not ack-eliciting                                   | only together with something else                               |

- Acknowledge only after **every** frame has been processed. That gives the engine a clean way to refuse work: if a stream has no room for another gap, drop the packet unacknowledged and the peer will repeat it.
- Keep at most 32 ranges per space (ngtcp2's number; quic-go keeps 64, quiche 68). When an acknowledged packet of ours contained an `ACK`, forget the ranges up to its largest number.
- Never forget the lower bound: everything below the lowest kept range counts as a duplicate.
- An endpoint that only acknowledges gets no acknowledgements itself. Add a `PING` about once per round trip. OpenSSL kept a record of every `ACK`-only packet for lack of this ([CVE-2026-63075][o-changes]).

Sending side: an `ACK` for a packet that was never sent is a protocol error. The largest number is a trivial check. A peer that lies about packets it did not get is caught only by **skipping a number** now and then ([§21.4][r9000-21.4]). quiche was made to send without limit by either lie ([CVE-2025-4820][a-quiche-opt], [CVE-2025-4821][a-quiche-ack]).

---

## Loss, probes and congestion

### Detection

Constants are those that [RFC 9002][r9002] recommends. A packet is lost if a later one has been acknowledged and it is either 3 packets older, or older than 9/8 × max(latest, smoothed) round trip, at least 1 ms.

> PTO = smoothed_rtt + max(4 × rttvar, 1 ms) + max_ack_delay

`max_ack_delay` counts only in the application space. Before the first sample, assume 333 ms and half of that as variation. One timer serves both purposes:

| State                                                                      | Timer                                                                                            | On expiry                                                                      |
| -------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------ |
| some packet waits for the time threshold                                   | the earliest such time over the spaces                                                           | declare lost, tell congestion control                                          |
| ack-eliciting packets in flight, or a client not yet known to be validated | last ack-eliciting packet + PTO × 2^count, earliest space; application space only once confirmed | send one or two ack-eliciting datagrams, **exempt from the window**; count + 1 |
| server at its amplification limit, or nothing in flight                    | off                                                                                              | —                                                                              |

A probe does not mean that a packet was lost, and it does not reduce the window. Two ack-eliciting losses more than 3 × PTO apart, with nothing in between acknowledged, are **persistent congestion**: the window falls to its minimum ([§7.6][r9002-7.6]).

### Retransmission

The RFC is explicit ([§13.3][r9000-13.3]):

> _"QUIC packets that are determined to be lost are not retransmitted whole. The same applies to the frames that are contained within lost packets. Instead, the information that might be carried in frames is sent again in new frames as needed."_

| Frame in the lost packet                                                                      | Reaction                                                                         |
| --------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| `STREAM`, `CRYPTO`                                                                            | mark the range unsent, unless acknowledged since, or the stream was reset        |
| `MAX_DATA`, `MAX_STREAM_DATA`, `MAX_STREAMS`                                                  | set a dirty flag; the **current** value is written, if the lost one was the last |
| `RESET_STREAM`, `STOP_SENDING`, `HANDSHAKE_DONE`, `NEW_CONNECTION_ID`, `RETIRE_CONNECTION_ID` | queue again, unchanged                                                           |
| `ACK`, `PING`, `PADDING`, `PATH_RESPONSE`, `DATAGRAM`, close                                  | nothing                                                                          |

So a sent record needs the number, time, size and flags, plus a few small entries (stream, offset, length), and never the bytes. Keep records of lost packets for another PTO: a late acknowledgement shows that the loss was spurious and saves the repetition.

### Congestion control and pacing

**NewReno** ([§7.3][r9002-7.3]) is enough for a client. The window starts at ten datagrams, limited to 14,720 octets; it doubles per round trip in slow start, halves on loss once per round trip, and never falls below two datagrams. It grows only while it is in use.

| Controller | Specified in                               | For                                          | Extra state per packet                          |
| ---------- | ------------------------------------------ | -------------------------------------------- | ----------------------------------------------- |
| NewReno    | [RFC 9002][r9002]                          | first version; a client that mostly receives | none                                            |
| CUBIC      | [RFC 9438][r9438], with [HyStart++][r9406] | servers and uploads over long paths          | none                                            |
| BBR        | [a draft][bbr], experimental               | servers on lossy or bufferbloated paths      | delivered count and two times, for rate samples |

Leave room in the interface: `onSent`, `onAcked`, `onLost`, `onEcnCe`, `window`, `pacingRate`. The sent record needs space for BBR's three values only if BBR is compiled in.

**A sender must pace or limit bursts** ([§7.7][r9002-7.7]). A token bucket at 1.25 × window / smoothed_rtt, with a capacity of at most ten datagrams, does both and needs one timer. `ACK`-only packets are not paced. Batching with segmentation offload wants larger bursts than pacing likes; the implementations settle near 10 to 64 packets, so make the capacity a parameter.

### ECN

Marking is optional. **Reporting is not, if the platform shows the bits** ([§13.4.1][r9000-13.4.1]). A sender that marks must verify the counts per path and stop on the first inconsistency ([§13.4.2][r9000-13.4.2]). [RFC 10055][r10055] lists the socket options for Linux, Apple and Windows. The engine takes the two bits as an argument with each datagram and returns two bits with each transmit.

### Packet size

QUIC needs paths that carry 1,200 octets and must not be fragmented: set the don't-fragment option on every platform ([§14][r9000-14]). A connection that stays at 1,200 is correct. Discovery ([RFC 8899][r8899]) sends a padded `PING` of the candidate size; its loss does not count as congestion, three losses end the size, and a raise timer of 600 s tries again. The gain is about a sixth fewer packets at 1,452 octets, so it belongs in the second version. Do not let the kernel cache packet sizes from ICMP messages: quic-go had to move to `IP_PMTUDISC_PROBE` ([CVE-2024-53259][a-goquic-icmp]).

---

## 0-RTT and replay

The client sends requests with keys from a ticket, before the server has proved anything. It must store, next to the ticket, the server's transport parameters except the [seven that may not be reused][r9000-7.4.1], and the HTTP/3 settings. If the server refuses, all streams are reset to nothing and the requests are sent again in 1-RTT ([RFC 9001 §4.6.2][r9001-4.6.2]). If it accepts, no limit may be lower than the remembered one.

An attacker can deliver the flight again. The defence is in HTTP: only [safe methods](./concepts.md#safe-and-idempotent-methods), and only if the caller agrees ([replay and retry](./concepts.md#replay-and-retry)). On AWS-LC a server must add a single-use store for tickets or accept repeats. **Recommendation:** no 0-RTT in the first client; keep the key slot and the packet type in the engine, because the experiment shows that adding it touches the adapter and the send path only.

---

## What a client-only first version may leave out

| May be left out                                              | Then it must still                                 | Must be there                                                     |
| ------------------------------------------------------------ | -------------------------------------------------- | ----------------------------------------------------------------- |
| Active migration, `preferred_address`                        | answer `PATH_CHALLENGE`                            | `NEW_CONNECTION_ID` and retirement                                |
| 0-RTT                                                        | —                                                  | session tickets and resumption                                    |
| Starting key updates                                         | close before 2^23 packets                          | answering key updates                                             |
| Version 2, compatible negotiation                            | discard Version Negotiation correctly              | version 1                                                         |
| Using `NEW_TOKEN`                                            | parse it                                           | Retry                                                             |
| CUBIC, BBR, HyStart++                                        | —                                                  | NewReno, persistent congestion, burst limit                       |
| Marking with ECN                                             | report counts                                      | acknowledgement rules, 32 ranges                                  |
| Packet size discovery                                        | stay at 1,200 with don't-fragment                  | padding of Initial packets                                        |
| `DATAGRAM` ([RFC 9221][r9221]), QUIC bit ([RFC 9287][r9287]) | not advertise them                                 | an error for unknown frames; unknown transport parameters ignored |
| Spin bit                                                     | set it to a random value                           | —                                                                 |
| Issuing connection IDs                                       | use a zero-length ID and one socket per connection | stateless reset detection                                         |
| Everything a server does: tokens, Retry, listener, 3 × limit | —                                                  | the PTO that keeps a blocked server going                         |

---

## Timers

A connection needs one deadline from its driver: the minimum of a fixed array.

| Timer                      | Set to                                                  | Client v1          |
| -------------------------- | ------------------------------------------------------- | ------------------ |
| loss or probe              | the table under [Detection](#detection)                 | yes                |
| delayed ack                | first unacknowledged eliciting packet + `max_ack_delay` | yes                |
| pacing                     | when the bucket allows the next datagram                | yes                |
| idle                       | [§10.1][r9000-10.1]                                     | yes                |
| handshake                  | the caller's connect deadline                           | yes                |
| end of closing or draining | 3 × PTO                                                 | shared socket only |
| old read keys              | 3 × PTO after an update                                 | yes                |
| keep-alive                 | below the idle timeout, only with open streams          | option             |
| path validation            | 3 × PTO of the new path                                 | later              |
| size discovery             | probe loss, or raise after 600 s                        | later              |

quinn-proto has [nine][q-timers], msquic [seven][ms-timers], lsquic [eighteen alarms][lsq-alarms]. The loss timer moves with almost every packet, so the driver should re-arm its loop timer only when the minimum becomes **earlier**, and otherwise check again on wake-up.

---

## Memory bound per connection

Everything below is allocated once from limits given at connect time, or taken from a pool of the loop. The numbers are candidates for the client, with a 1 MiB connection window.

| State                                | Rule                                                                   | Candidate              | Worst case                       |
| ------------------------------------ | ---------------------------------------------------------------------- | ---------------------- | -------------------------------- |
| Stream reassembly                    | 4 KiB blocks at fixed offsets, so a gap cannot pin more than its block | connection window      | 1 MiB + 8 KiB per open stream    |
| Received ranges per stream           | beyond the limit, drop the packet unacknowledged                       | 32 ranges              | 512 B per stream                 |
| Sent records                         | stop sending new data when full, never close                           | 1,024 of 64 B          | 64 KiB                           |
| Retransmission data                  | borrowed from the caller, returned on acknowledgement                  | the send window        | caller's                         |
| `CRYPTO` reassembly                  | close when exceeded in the handshake; 4 KiB after it                   | 32 KiB over all levels | 32 KiB                           |
| Packets without keys yet             | drop when full                                                         | 10 datagrams of 1,500  | 15 KiB                           |
| Received packet ranges               | forget the oldest                                                      | 32 in each of 3 spaces | 1.5 KiB                          |
| Peer's IDs, active and being retired | close when exceeded                                                    | 4 and 8                | 1 KiB                            |
| `PATH_CHALLENGE` to answer           | keep the newest                                                        | 3                      | 24 B                             |
| Key contexts                         | six in the handshake, four after an update                             | —                      | 10.6 KiB OpenSSL, 5.0 KiB AWS-LC |
| TLS object                           | measured                                                               | —                      | 8.5 KiB OpenSSL, 4.2 KiB AWS-LC  |

Without stream data this is about 130 KiB at worst, and about 20 KiB for an idle connection once the handshake buffers and records have gone back to the pool. A window of 1 MiB limits one connection to 84 Mbit/s over 100 ms, which is a reason to make it a budget as [proposed for HTTP/2](./comparison.md#http-2-receive-windows).

The block rule matters. The alternative, keeping the received datagrams alive, lets a peer pin a 1,500-octet buffer with one octet of data. quinn accounted 125 MB while holding about 3 GB ([advisory][a-quinn-pin]), and OpenSSL's stack had the same flaw ([CVE-2026-54873][o-changes]).

---

## Cost of packet protection

[`packet-protection.d`][x-pp] first reproduces every vector of [RFC 9001 Appendix A][r9001-A], then measures. Packets are 1,200 octets, protected in place; "send" is seal, mask and nonce, "receive" the reverse. The figure is the first decile in nanoseconds, on a Ryzen 9 7940HX.

| Library, suite                   | Seal    | Mask | Send    | Receive | Forged packet | Send, GiB/s |
| -------------------------------- | ------- | ---- | ------- | ------- | ------------- | ----------- |
| OpenSSL 3.5.9, AES-128-GCM       | 188     | 20   | 209–212 | 222–231 | 228           | 5.3         |
| OpenSSL 3.5.9, AES-256-GCM       | 211     | 23   | 233     | 242–245 | 242           | 4.8         |
| OpenSSL 3.5.9, ChaCha20-Poly1305 | 678–688 | 114  | 792–798 | 811–816 | 806–814       | 1.4         |
| AWS-LC 5.12.0, AES-128-GCM       | 178     | 6    | 184–186 | 181–184 | 209           | 6.0         |
| AWS-LC 5.12.0, AES-256-GCM       | 192     | 8    | 200     | 197     | 226           | 5.6         |
| AWS-LC 5.12.0, ChaCha20-Poly1305 | 469–484 | 89   | 562–573 | 586–594 | 592–612       | 2.0         |

- **Allocations per packet: none,** in either library, for sealing, opening and refusing.
- **Allocations per key:** 35 on OpenSSL and 2 on AWS-LC, in 2.8–4.2 µs and 0.6–2.3 µs. That happens six times in a handshake and once per key update.
- **A forged packet costs as much as a real one.** An attacker who knows the connection ID can spend our time at the price of bandwidth. There is nothing to optimize; count failures, and stop at the limit.
- **Batching header masks helps only OpenSSL with AES:** 14 ns each in groups of sixteen, instead of 20. It is not worth an interface in the first version.
- Offer AES first when the processor has the instructions, and ChaCha20-Poly1305 first when it has not.

---

## Attacks and the rule that stops each

Published advisories only. The general limits are in [security](./security.md#limits-and-defaults).

| Attack                                             | Seen in                                                                                                                                                                            | Rule for the engine                                                                            |
| -------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Acknowledging unsent or unreceived packets         | quiche [CVE-2025-4821][a-quiche-ack], [CVE-2025-4820][a-quiche-opt]; ngtcp2 [CVE-2024-52811][a-ng-ack]                                                                             | validate the whole `ACK` before using any of it; skip numbers at random                        |
| `PATH_CHALLENGE` flood                             | quic-go [CVE-2023-49295][a-goquic-path]; quiche [CVE-2023-6193][a-quiche-path]; OpenSSL [CVE-2026-34183][o-changes]                                                                | three pending responses, newest wins                                                           |
| Connection ID flood                                | quic-go [CVE-2024-22189][a-goquic-cid]; quiche [CVE-2024-1410][a-quiche-cid], [CVE-2025-7054][a-quiche-loop]; quinn [advisory][a-quinn-cid]; quicly [CVE-2023-50247][a-quicly-cid] | bound the retirements that wait for acknowledgement, then close                                |
| Retiring IDs that are in use or in the wrong space | msquic [CVE-2026-135352][a-ms-uaf], [advisory][a-ms-0rtt]                                                                                                                          | table of frame types allowed per packet type, checked before dispatch                          |
| Opening streams through side frames                | quinn [advisory][a-quinn-streams]                                                                                                                                                  | one function resolves a stream ID, and it checks the limit                                     |
| `CRYPTO` reassembly                                | quiche [CVE-2024-1765][a-quiche-crypto]; s2n-quic [CVE-2026-10740][a-s2n-crypto], where one datagram caused about 9.4 MB                                                           | one cap over all levels, in memory and not in offsets                                          |
| Tiny or overlapping stream fragments               | quinn [advisory][a-quinn-frag]; quicly [advisory][a-quicly-frag]; OpenSSL [CVE-2026-42772][o-changes]                                                                              | fixed blocks, 32 gaps, no linear scans                                                         |
| Handshake flood                                    | OpenSSL [CVE-2026-14456][o-changes], an unlimited queue of new connections                                                                                                         | server: Retry above a number of half-open connections; no state before the first valid Initial |
| Amplification                                      | lsquic [209 ×][a-lsq-amp]; quicly [about 200 ×][a-quicly-amp]; msquic [CVE-2026-103577][a-ms-amp]                                                                                  | one counter per path, checked where datagrams are built                                        |
| Hostile server against a client                    | quinn [Retry token][a-quinn-retry], [transport parameters][a-quinn-tp]; quicly [late Retry][a-quicly-retry]; msquic [late negotiation][a-ms-vn]                                    | a table of what is acceptable in each state; everything else is dropped                        |

One budget for odd behaviour, [as for HTTP/2](./security.md#one-budget-for-odd-behaviour), covers what this list does not: ngtcp2 has [one][ng-glitch], refilled over time.

---

## Recommended engine in D

The shape is the `handle`/`poll` form that [sans-I/O cores](./sans-io.md#lessons-for-sparkles-http) recommends for multiplexed protocols. The sketch shows ownership, not final names.

```d
struct QuicConnection                       // move-only; sized by QuicLimits at connect
{
@safe nothrow @nogc:
    // Inputs. Time and randomness are always arguments.
    static Expected!(QuicConnection, QuicError)
         connect(in QuicConfig, TlsSession, Path, Instant now, ref Random);
    void receive(Path, Ecn, scope ubyte[] datagram, Instant now); // opened in place
    void onTimeout(Instant now);
    void onSendFailed(size_t datagramSize);                       // "message too long"

    // Outputs. The driver asks until each says there is nothing.
    Transmit poll(Instant now, return scope ubyte[] buffer, size_t maxDatagrams);
    Instant  nextDeadline() const;
    bool     nextEvent(out QuicEvent event);                      // valid until the next call

    // Streams.
    Expected!(StreamId, QuicError) open(Direction);
    Expected!(size_t, QuicError)   write(StreamId, scope const(ubyte)[] bytes, bool fin);
    Expected!(void, QuicError)     lend(StreamId, SendBlock block, bool fin);
    const(ubyte)[] peek(StreamId) return scope;
    void     consume(StreamId, size_t n);                         // returns credit
    void     reset(StreamId, ulong code);
    void     stopSending(StreamId, ulong code);
    void     close(ulong code, scope const(char)[] reason, Instant now);
}
```

**Inputs.** The driver receives into its own buffer, from a buffer ring if it likes, and lends each datagram for the duration of `receive`. Packets are opened in place. Stream data is copied into the connection's blocks unless a reader is waiting and the data is the next in order; then `nextEvent` may lend the slice from the datagram, and the driver keeps that buffer until events are drained.

**Outputs.** `poll` writes up to `maxDatagrams` equal datagrams into the caller's buffer and returns the length, the segment size, the path and the ECN bits: exactly what a send with segmentation offload takes. The buffer is the caller's, so it stays frozen while the kernel has it, and the engine carries on into the next one. There is no `onSent(n)`: a datagram that was not sent is one that was lost. The only failure the engine wants to hear about is "too long".

**Buffer ownership of what is sent.** Encryption reads the plaintext and writes the datagram, so the copy costs nothing extra. But the plaintext must survive until the **acknowledgement**, one round trip or several later. `write` copies small things such as request heads into engine blocks. `lend` takes a move-only block and returns it in an event once acknowledged or no longer needed. A `scope` slice cannot be used for a body without copying, which the HTTP layer must know: this differs from HTTP/1.1 and HTTP/2 over TLS, where a completed send ends the obligation.

**Backpressure.** Unconsumed data withholds credit; full sent records or a full window make `write` accept less; a full event queue makes the driver drain before the next `receive`.

**Driver.** For each wake-up: `receive` everything that has arrived, drain events, `poll` until empty, then arm the timer. An endpoint object above it is needed only when connections share a socket: it maps connection IDs, and later accepts connections.

**TLS.** A small interface (feed at a level, advance, secrets, output per level), with two implementations as in [`quic_tls.d`][x-tls]. Callbacks stay inside the adapter, where they only append to fixed buffers.

**Tests.** Two engines in one process, `TestClock`, and a link that drops, repeats, reorders and marks. Vectors from RFC 9001. ngtcp2 as the other end of a differential test, and one test for each row of the attack table.

### Size of the work

Lines of D that are neither blank nor comments. The estimate leans on the sizes of [quinn-proto and ngtcp2](./quic-implementations.md#size) by file, and on the experiments, whose loss-free endpoint needs 435 lines and whose TLS adapter 266.

| Part                                                                     | Lines      | Compare quinn-proto         | Risk                                    |
| ------------------------------------------------------------------------ | ---------- | --------------------------- | --------------------------------------- |
| 1. Integers, headers, frames, transport parameters                       | 2,000      | 2,400                       | low; fuzz it                            |
| 2. Packet protection, key phases, TLS adapter                            | 900        | 740, on another TLS library | medium; prototype exists                |
| 3. Acknowledgements, loss, PTO, sent records                             | 1,300      | 1,100 and part of 7         | high; correctness shows only under loss |
| 4. NewReno, pacing                                                       | 300        | 240                         | low                                     |
| 5. Streams, flow control, reassembly, send ranges                        | 2,500      | 2,100                       | high; most advisories are here          |
| 6. Connection IDs, Retry, reset, close, versions                         | 800        | 600 and part of 7           | medium                                  |
| 7. Connection: dispatch, packet assembly, states, timers                 | 2,500      | 3,500                       | high; everything meets here             |
| **Client engine**                                                        | **10,300** | **15,900 with the server**  |                                         |
| 8. Tests and simulator                                                   | 10,000+    | ngtcp2: 29,700 for 28,300   | the larger half                         |
| 9. Later: server side                                                    | 2,000      | 1,600                       | medium; exposed to unknown peers        |
| 10. Later: CUBIC, HyStart++, size discovery, 0-RTT, migration, version 2 | 2,000      | 1,200 and part of 7         | medium; each on its own                 |

This does not include the UDP driver, HTTP/3 or QPACK. Parts 1, 2 and 4 can be tested alone. Parts 3, 5 and 7 cannot be called working before the simulator in part 8 exists, so **build the simulator first**. Whether to write this at all, or bind ngtcp2 to begin with, is discussed [here](./quic-implementations.md#bind-or-write).

---

## Not verified

- Behaviour under real loss: the experiments' endpoint has no recovery. Interoperability was tested against OpenSSL only.
- macOS and Windows: nothing was run there. ECN and don't-fragment options are quoted from the RFC and an advisory.
- The line estimate is a judgement. The memory candidates are proposals, and only the TLS and key figures in that table are measured.
- The BBR draft was not read beyond its status and its state per packet as others implement it.

## Sources

- [RFC 9000][r9000], [9001][r9001], [9002][r9002] and the documents in the table above
- [`SSL_set_quic_tls_cbs`][o-pod], OpenSSL's [`quic_tls_api.c`][o-keep] and [`CHANGES.md`][o-changes]; AWS-LC's [`ssl.h`][aws-method]
- ngtcp2's [OpenSSL adapter][ng-ossl-level]
- Experiments: [`tls-handshake.d`][x-hs], [`packet-protection.d`][x-pp], [`openssl-interop.d`][x-io], [`quic_endpoint.d`][x-ep], [`quic_tls.d`][x-tls]
- Related: [QUIC implementations](./quic-implementations.md), [sans-I/O cores](./sans-io.md), [TLS](./tls.md), [security](./security.md)

<!-- References -->

[x-hs]: ./quic-experiments/tls-handshake.d
[x-pp]: ./quic-experiments/packet-protection.d
[x-io]: ./quic-experiments/openssl-interop.d
[x-tls]: ./quic-experiments/support/src/quic_tls.d
[x-ep]: ./quic-experiments/support/src/quic_endpoint.d
[bbr]: https://datatracker.ietf.org/doc/draft-ietf-ccwg-bbr/07/
[ackfreq]: https://datatracker.ietf.org/doc/draft-ietf-quic-ack-frequency/14/
[a-goquic-cid]: https://github.com/quic-go/quic-go/security/advisories/GHSA-c33x-xqrf-c478
[a-goquic-hd]: https://github.com/quic-go/quic-go/security/advisories/GHSA-47m2-4cr7-mhcw
[a-goquic-icmp]: https://github.com/quic-go/quic-go/security/advisories/GHSA-px8v-pp82-rcvr
[a-goquic-path]: https://github.com/quic-go/quic-go/security/advisories/GHSA-ppxx-5m9h-6vxf
[a-lsq-amp]: https://github.com/litespeedtech/lsquic/security/advisories/GHSA-fg6p-g89q-65wr
[a-ms-0rtt]: https://github.com/microsoft/msquic/security/advisories/GHSA-67g9-c3p9-jmv7
[a-ms-amp]: https://github.com/microsoft/msquic/security/advisories/GHSA-2wmx-wr58-c2hg
[a-ms-uaf]: https://github.com/microsoft/msquic/security/advisories/GHSA-4jrm-58g5-fxfv
[a-ms-vn]: https://github.com/microsoft/msquic/security/advisories/GHSA-x27h-8xvw-8cvx
[a-ng-ack]: https://github.com/ngtcp2/ngtcp2/security/advisories/GHSA-4gmv-gf46-r4g5
[a-quiche-ack]: https://github.com/cloudflare/quiche/security/advisories/GHSA-6m38-4r9r-5c4m
[a-quiche-cid]: https://github.com/cloudflare/quiche/security/advisories/GHSA-xhg9-xwch-vr7x
[a-quiche-crypto]: https://github.com/cloudflare/quiche/security/advisories/GHSA-78wx-jg4j-5j6g
[a-quiche-loop]: https://github.com/cloudflare/quiche/security/advisories/GHSA-m3hh-f9gh-74c2
[a-quiche-opt]: https://github.com/cloudflare/quiche/security/advisories/GHSA-2v9p-3p3h-w56j
[a-quiche-path]: https://github.com/cloudflare/quiche/security/advisories/GHSA-w3vp-jw9m-f9pm
[a-quicly-amp]: https://github.com/h2o/quicly/security/advisories/GHSA-cj7w-j33x-6vhg
[a-quicly-cid]: https://github.com/h2o/quicly/security/advisories/GHSA-9h2v-5p8c-4wrr
[a-quicly-credit]: https://github.com/h2o/quicly/security/advisories/GHSA-f7qr-4p37-9gx9
[a-quicly-frag]: https://github.com/h2o/quicly/security/advisories/GHSA-9gwh-cwmc-grjp
[a-quicly-retry]: https://github.com/h2o/quicly/security/advisories/GHSA-jqmp-q8gx-hpvr
[a-quicly-zero]: https://github.com/h2o/quicly/security/advisories/GHSA-899f-49jq-pfh8
[a-quinn-cid]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-hmxj-32vh-65vr
[a-quinn-frag]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-4w2j-m93h-cj5j
[a-quinn-pin]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-qfwj-vfxf-92j2
[a-quinn-retry]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-wppq-2f6r-wfvm
[a-quinn-streams]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-53rm-773f-4q8c
[a-quinn-tp]: https://github.com/quinn-rs/quinn/security/advisories/GHSA-6xvm-j4wr-6v98
[a-s2n-crypto]: https://github.com/aws/s2n-quic/security/advisories/GHSA-9q54-f358-3fqf
[aws-early]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L4160-L4170
[aws-method]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L4025-L4030
[aws-replay]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L4193-L4194
[lsq-alarms]: https://github.com/litespeedtech/lsquic/blob/c2cec6d18608432039ff414d503edca9326a3cc1/src/liblsquic/lsquic_alarmset.h#L23-L44
[ms-timers]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/core/operation.h#L191-L203
[ng-glitch]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/lib/ngtcp2_settings.h#L34-L39
[ng-ossl-level]: https://github.com/ngtcp2/ngtcp2/blob/4f5ce7f003b4a2ef8796022ca24b0d52c935c158/crypto/ossl/ossl.c#L1162-L1168
[o-changes]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/CHANGES.md
[o-keep]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/quic/quic_tls_api.c#L95-L108
[o-pod]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/doc/man3/SSL_set_quic_tls_cbs.pod?plain=1#L104-L108
[q-timers]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-proto/src/connection/timer.rs#L4-L23
[r10055]: https://www.rfc-editor.org/rfc/rfc10055
[r10069]: https://www.rfc-editor.org/rfc/rfc10069
[r8899]: https://www.rfc-editor.org/rfc/rfc8899
[r8999]: https://www.rfc-editor.org/rfc/rfc8999
[r9000]: https://www.rfc-editor.org/rfc/rfc9000
[r9000-10.1]: https://www.rfc-editor.org/rfc/rfc9000#section-10.1
[r9000-10.2]: https://www.rfc-editor.org/rfc/rfc9000#section-10.2
[r9000-10.2.3]: https://www.rfc-editor.org/rfc/rfc9000#section-10.2.3
[r9000-10.3.1]: https://www.rfc-editor.org/rfc/rfc9000#section-10.3.1
[r9000-12.3]: https://www.rfc-editor.org/rfc/rfc9000#section-12.3
[r9000-13.2]: https://www.rfc-editor.org/rfc/rfc9000#section-13.2
[r9000-13.3]: https://www.rfc-editor.org/rfc/rfc9000#section-13.3
[r9000-13.4.1]: https://www.rfc-editor.org/rfc/rfc9000#section-13.4.1
[r9000-13.4.2]: https://www.rfc-editor.org/rfc/rfc9000#section-13.4.2
[r9000-14]: https://www.rfc-editor.org/rfc/rfc9000#section-14
[r9000-17.2.5]: https://www.rfc-editor.org/rfc/rfc9000#section-17.2.5
[r9000-21.4]: https://www.rfc-editor.org/rfc/rfc9000#section-21.4
[r9000-3]: https://www.rfc-editor.org/rfc/rfc9000#section-3
[r9000-4.5]: https://www.rfc-editor.org/rfc/rfc9000#section-4.5
[r9000-5.1.2]: https://www.rfc-editor.org/rfc/rfc9000#section-5.1.2
[r9000-6.2]: https://www.rfc-editor.org/rfc/rfc9000#section-6.2
[r9000-7.4.1]: https://www.rfc-editor.org/rfc/rfc9000#section-7.4.1
[r9000-7.5]: https://www.rfc-editor.org/rfc/rfc9000#section-7.5
[r9000-8.1]: https://www.rfc-editor.org/rfc/rfc9000#section-8.1
[r9000-8.2.2]: https://www.rfc-editor.org/rfc/rfc9000#section-8.2.2
[r9000-9]: https://www.rfc-editor.org/rfc/rfc9000#section-9
[r9000-9.4]: https://www.rfc-editor.org/rfc/rfc9000#section-9.4
[r9001]: https://www.rfc-editor.org/rfc/rfc9001
[r9001-4]: https://www.rfc-editor.org/rfc/rfc9001#section-4
[r9001-4.1.2]: https://www.rfc-editor.org/rfc/rfc9001#section-4.1.2
[r9001-4.6.2]: https://www.rfc-editor.org/rfc/rfc9001#section-4.6.2
[r9001-4.9]: https://www.rfc-editor.org/rfc/rfc9001#section-4.9
[r9001-5.7]: https://www.rfc-editor.org/rfc/rfc9001#section-5.7
[r9001-6]: https://www.rfc-editor.org/rfc/rfc9001#section-6
[r9001-6.6]: https://www.rfc-editor.org/rfc/rfc9001#section-6.6
[r9001-A]: https://www.rfc-editor.org/rfc/rfc9001#appendix-A
[r9002]: https://www.rfc-editor.org/rfc/rfc9002
[r9002-6.2.2]: https://www.rfc-editor.org/rfc/rfc9002#section-6.2.2
[r9002-6.2.2.1]: https://www.rfc-editor.org/rfc/rfc9002#section-6.2.2.1
[r9002-7.3]: https://www.rfc-editor.org/rfc/rfc9002#section-7.3
[r9002-7.6]: https://www.rfc-editor.org/rfc/rfc9002#section-7.6
[r9002-7.7]: https://www.rfc-editor.org/rfc/rfc9002#section-7.7
[r9221]: https://www.rfc-editor.org/rfc/rfc9221
[r9287]: https://www.rfc-editor.org/rfc/rfc9287
[r9368]: https://www.rfc-editor.org/rfc/rfc9368
[r9369]: https://www.rfc-editor.org/rfc/rfc9369
[r9369-3]: https://www.rfc-editor.org/rfc/rfc9369#section-3
[r9369-4]: https://www.rfc-editor.org/rfc/rfc9369#section-4
[r9406]: https://www.rfc-editor.org/rfc/rfc9406
[r9438]: https://www.rfc-editor.org/rfc/rfc9438
[r9743]: https://www.rfc-editor.org/rfc/rfc9743
[r9846]: https://www.rfc-editor.org/rfc/rfc9846
[r9959]: https://www.rfc-editor.org/rfc/rfc9959
