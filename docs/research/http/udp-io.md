# UDP for QUIC

What a QUIC stack needs from a UDP socket on Linux, macOS and Windows, what batching and segmentation offload are worth, and what `sparkles:event-horizon` must gain before HTTP/3 can use it.

| Field                 | Value                                                                                                                                     |
| --------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| Kernel source read    | Linux v6.18 [`7d0a66e4bb90`][lnx], xnu [`f6217f891ac0`][xnu]                                                                              |
| Implementations read  | [quinn-udp][quinn], [msquic][msquic]                                                                                                      |
| `event-horizon` state | commit [`64eedfcde24b`][eh]: `OpSendTo` and `OpRecvFrom`, Linux only                                                                      |
| Experiments           | [`udp-offload.d`][x-off] (cost), [`udp-options.d`][x-opt] (every option below on Linux)                                                   |
| Not run               | macOS, Windows, any network card                                                                                                          |
| Companion pages       | [QUIC transport](./quic.md), [HTTP/3](./http3.md), [zero copy](./zero-copy.md), [platforms](./platforms.md), [kernel I/O](./kernel-io.md) |

**Last reviewed:** December 31, 2026

---

## Overview

### The answer in short

1. **Cost follows the number of trips through the stack, not the number of system calls.** Over loopback a 1,200-byte datagram costs 3.9 µs with our present verbs and 0.12 µs with segmentation offload in both directions: a factor of 30. `sendmmsg` and `recvmmsg` save 18% over separate calls.
2. **Offload needs control messages, and we have none.** The present verbs pass an address and one buffer. That one gap blocks segmentation, ECN and the local address. They also do not say when a datagram was cut.
3. **A datagram has five facts beside its bytes:** peer, local address, ECN bits, segment size, and whether it was cut. One send and one receive operation with those fields suffice for every platform.
4. **Linux has everything, macOS has no segmentation offload, Windows has it with known faults.** Firefox ships it on Linux and Android, and switched it off on Windows.
5. **`io_uring` adds nothing measurable** to a loop that already uses offload. Its value here is that the same loop waits for everything else.

### The size of the problem

[Sealing a 1,200-byte packet](./quic.md#cost-of-packet-protection) takes about 0.21 µs. With one call per datagram the kernel costs far more than the cryptography; with offload, less. This is the difference between a stack limited by the kernel and one limited by AES.

---

## Measured

One pinned thread sends 54 datagrams of 1,200 bytes, the most that fit one offloaded send, then receives all of them ([`udp-offload.d`][x-off], Linux 6.18.26, Ryzen 9 7940HX, best of nine). The thread does both ends and the kernel's work between them, so bytes per second here are bytes per CPU second.

| Form                                          | ns per datagram | GB per CPU second | Against today | Calls per datagram  |
| --------------------------------------------- | --------------- | ----------------- | ------------- | ------------------- |
| **`OpSendTo`, `OpRecvFrom` (today)**          | 3,856           | 0.31              | 1.0×          | batched by the ring |
| `sendto`, `recvfrom`                          | 3,616           | 0.33              | 1.1×          | 2                   |
| The same on a connected sender                | 3,359           | 0.36              | 1.1×          | 2                   |
| `sendmmsg`, `recvmmsg`                        | 2,965           | 0.40              | 1.3×          | 0.04                |
| GSO, `recvmmsg`                               | 854             | 1.41              | 4.5×          | 0.04                |
| **GSO, GRO**                                  | **122**         | **9.84**          | **31.6×**     | 0.04                |
| Ring: `SENDMSG` with GSO, multishot `RECVMSG` | 873             | 1.37              | 4.4×          | 0.04                |
| Ring: the same with GRO                       | 130             | 9.26              | 29.8×         | 0.02                |

- **Loopback flatters the last rows.** The 54 datagrams cross as one packet and are never split. A card splits them in hardware or the kernel does it just before the driver, and a receiver only gets what its card or driver joins.
- Connecting the sender saves 7%: the route is looked up once.
- With 0.21 µs for each of sealing and opening, the sum per datagram goes from about 4.3 µs to 0.54 µs. This is arithmetic, not a run.

### Published numbers

| Source                                   | Result                                                                                               | Conditions                                                |
| ---------------------------------------- | ---------------------------------------------------------------------------------------------------- | --------------------------------------------------------- |
| [de Bruijn and Dumazet][gso-paper], 2018 | At line rate, cycles per second: UDP 2,801 M; with GSO 1,727 M; TCP with hardware segmentation 618 M | 10 Gbit/s sender. 812,000 against 18,248 calls per second |
| The same, quoting Mellanox               | 2× from GSO, another 3× with the card doing it                                                       | `mlx5`, kernel 4.19                                       |
| [Inden, Firefox][inden], 2025            | From under 1 to 4 Gbit/s                                                                             | "extreme cases", processor-bound benchmark                |
| [Inden, slides][inden-slides], 2025      | GRO in the field: 75th percentile of reads carry 2 or more packets, 95th 10 or more                  | Firefox Nightly on Linux                                  |
| The same                                 | 11% from the multi-message calls                                                                     | Loopback transfer                                         |

The 2018 paper states the finding we reproduced: _"it is not sufficient to batch system calls with sendmmsg. The protocol needs true segmentation offload."_

---

## Linux

### Segmentation offload (GSO)

A control message `UDP_SEGMENT` with a 16-bit size turns one buffer into many datagrams to one address. The last may be shorter. What we found ([`udp-options.d`][x-opt]):

| Send                                                | Answer                                                    |
| --------------------------------------------------- | --------------------------------------------------------- |
| 128 segments                                        | Accepted                                                  |
| 129 segments                                        | `EINVAL`                                                  |
| More than 65,507 bytes in total                     | `EMSGSIZE`                                                |
| A segment one byte larger than the interface allows | `EMSGSIZE`, in every path MTU mode                        |
| A card or driver that cannot do it                  | `EIO`, sometimes `EINVAL` ([quinn][q-eio]); not seen here |

**The limit is [128][k-maxseg], not 64.** The 2018 paper and Cloudflare's [post][cf] say 64, which older kernels had. A program should use at most 64, and never more than 65,507 bytes. In practice pacing sets a lower limit.

**The failure on some paths must be handled.** quinn [turns segmentation off for the socket][q-eio] on `EIO` or `EINVAL` and sends again. msquic [opens two sockets at start and sends itself a segmented datagram][ms-probe], to _"make sure everything **actually** works"_. A probe over loopback says nothing about the card, so both are needed.

### Receive offload (GRO)

`UDP_GRO` lets the socket receive several datagrams of one flow in one buffer. A control message gives the segment size as an `int`, and is **absent** when there is only one datagram.

- Two sends of 1200 + 1200 + 600 arrived as two buffers of 3,000. A short datagram ends a group.
- **The receive buffer must hold 64 KiB.** With 2,048 bytes, a group of 12,000 lost all but its first 2,048 bytes. The kernel sets `MSG_TRUNC` and drops the rest.
- The kernel joins [at most 64][k-gro].

### Batching calls

`sendmmsg` and `recvmmsg` help when datagrams go to **different** peers, which offload cannot join. A client with one socket per connection has no such case; quinn [prefers offload to `sendmmsg`][inden] for that reason. A server that sends short answers to many peers does. On our loop, several submissions entered together have the same effect without a new verb.

### Fragmentation and path MTU

[RFC 9000 §14][r9000-14] says _"UDP datagrams MUST NOT be fragmented at the IP layer"_ and requires the don't-fragment bit where possible. In a private namespace with an MTU of 1,500:

| `IP_MTU_DISCOVER` | 1,472 bytes | 1,473 bytes            | Meaning                                              |
| ----------------- | ----------- | ---------------------- | ---------------------------------------------------- |
| `WANT`            | Sent        | **Sent, in fragments** | Uses the kernel's cached path MTU                    |
| `DO`              | Sent        | `EMSGSIZE`             | Never fragments; fails above the cached path MTU too |
| `PROBE`           | Sent        | `EMSGSIZE`             | Never fragments; ignores the cached path MTU         |

**Use [`PROBE`][k-pmtu].** QUIC probes the path with its own packets ([§14.3][r9000-14.3]) and must not trust an ICMP message until it has checked it. `EMSGSIZE` on a probe means "too large for the interface"; treat the probe as lost, not the connection. For IPv6 the options are `IPV6_MTU_DISCOVER` and `IPV6_DONTFRAG`; a dual-stack socket needs both families set.

### ECN and addresses

- `IP_RECVTOS` and `IPV6_RECVTCLASS` deliver the byte that carries the ECN bits. **The types differ**: IPv4 receives an `unsigned char` and sends an `int`. All four marks went through. [RFC 10055][r10055] lists every platform's form.
- `IP_PKTINFO` tells which local address a datagram was sent to. On a wildcard socket we sent to `127.0.0.9`; a plain reply left from `127.0.0.1`, a reply with that address in the control message left from `127.0.0.9`. A server on a wildcard address needs this, because a client discards an answer from another address. A connected client does not.
- An `EINVAL` can come from the control messages themselves. Android up to API level 25 [refused a send with an ECN bit][inden]; quinn then repeats it without them.

### Connected or not

| Property                                       | Unconnected | Connected                              |
| ---------------------------------------------- | ----------- | -------------------------------------- |
| A port nobody has open                         | Silence     | **`ECONNREFUSED`** on the next receive |
| Cost per datagram                              | 3.6 µs      | 3.4 µs                                 |
| Datagrams from other addresses                 | Delivered   | Dropped by the kernel                  |
| A server's preferred address, or a second path | Works       | Needs another socket                   |

**A client should connect.** The refused port matters most: it turns a wait for a timeout into an immediate fall-back to TCP. It is a hint from the network, and an attacker who sees the traffic can forge it, so it may end an attempt but not an established connection. A server cannot connect its shared socket.

### Many threads on one port

Each loop opens its own socket with `SO_REUSEPORT`; the kernel hashes addresses and ports over them. That breaks when a client's address changes, which QUIC allows. A **classic** BPF program can choose the socket from the payload instead, and needs no privilege. A three-instruction program that reads one byte sent 256 of 256 datagrams, from 256 source ports, to the socket the byte named.

The server chooses its [connection IDs](./quic.md#connection-ids-and-paths), so it can put a loop number there. Initial packets carry an ID the client invented, so any loop must accept them. msquic uses the same hook to [steer by the receiving CPU][ms-cbpf]. A classic program cannot be updated with a table, so the number of sockets is fixed while it runs. All of this is for a server; a client-only first version skips it.

### Pacing

[RFC 9002 §7.7][r9002-7.7]: _"Senders MUST either use pacing or limit such bursts."_ The initial congestion window is the suggested limit.

- `SO_TXTIME` attaches a time to a message. **It is accepted and ignored** when the interface has no queue that reads it: a datagram due in 20 ms arrived after 8 µs. The host's default queue is `fq_codel`, not `fq`. Nothing tells the program.
- One message has [one time][k-txtime]. In v6.18 a segmented send leaves as one burst. [Kempf et al.][quicsteps] needed a kernel patch to pace inside it.
- In that study, at 40 Mbit/s, segmentation did not cause loss: 6 packets dropped with it, 161 without, at 31.1 against 31.7 Mbit/s. The authors trace the difference to an early end of slow start.

**Pace with the loop's timer and limit a burst to ten datagrams**, as [Firefox does][inden-slides]. That keeps most of the gain. `SO_TXTIME` can wait.

### Receive buffer

The default receive buffer of 212,992 bytes held **98** datagrams of 1,200 bytes, because the kernel charges for its own structures. With `UDP_GRO` it held 162, three groups of 54. At 1 Gbit/s, 98 datagrams are 0.9 ms. Set `SO_RCVBUF` to 1 MiB or more; the kernel [caps it silently][k-rmem] at `net.core.rmem_max`, so read it back. `SO_RXQ_OVFL` counts drops and is worth recording: a full local buffer looks like congestion to the protocol.

### Through `io_uring`

- `SENDMSG` and `RECVMSG` carry control messages. The header, address, control space and vector must stay in place until completion.
- Multishot `RECVMSG` writes [a header][k-out], then the address, control and payload, into one provided buffer. msquic's ring datapath [does this][ms-ring]. In our run it cost the same as `recvmsg`. It saves submissions when datagrams come singly.
- With GRO each buffer needs 64 KiB plus the header. Eight per loop, shared by all sockets, are 512 KiB. A receive per connection with a buffer of its own would hold 64 KiB per idle connection.
- The result of a cut datagram is the buffer's length. **Only the header's flags show `MSG_TRUNC`.** `OpRecvFrom` [does not look][eh-recv], so today a cut datagram is indistinguishable from a whole one. Decryption would fail and the packet would count as lost.
- `SEND_ZC` works on UDP but [has little to save](./zero-copy.md#which-http-paths-become-zero-copy).

---

## macOS

| Need             | What there is                                                                                                                         |
| ---------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| Segmentation     | **None**, either way                                                                                                                  |
| Several per call | `sendmsg_x` and `recvmsg_x`, private                                                                                                  |
| ECN              | `IP_RECVTOS`; the control message has type [`IP_RECVTOS`, not `IP_TOS`][r10055]. An IPv6 socket reports IPv4 traffic as `IPV6_TCLASS` |
| Don't fragment   | [`IP_DONTFRAG`][x-in] and `IPV6_DONTFRAG`                                                                                             |
| Local address    | `IP_PKTINFO`, `IPV6_PKTINFO`                                                                                                          |
| Loop             | `kqueue` readiness, then `recvmsg` until it would block                                                                               |

**The private calls.** Their header says _"This a private system call, the API is subject to change"_ ([xnu][x-hdr]). `sendmsg_x` takes the fast path only for [a connected datagram socket][x-fast], and by the header it accepts neither an address nor control messages. Both take [at most 256][x-max] by default. Firefox measured a gain, [then decided not to ship it][inden], _"not knowing how MacOS would behave, in case Apple ever decides to remove it"_. quinn looks the symbols up at run time and leaves them off by default.

**A bug to know.** quinn sets a minimum `SO_SNDBUF`, because a non-blocking send with control messages returns `EWOULDBLOCK` [when the payload is at or just under the send buffer's size][q-apple]. A loop that waits for writability would wait for ever.

**Network.framework** has QUIC since [macOS 12][ap-quic] and a [batch block for UDP][ap-batch] since 10.14. Apple [calls it the best choice][ap-choose] for flows between two peers. It owns the socket, runs callbacks on dispatch queues, and hides the packet from our engine, so it fits neither the loop nor one QUIC engine on all platforms. Using it only as a datagram carrier would lose the loop and gain batching we could not measure.

**Decision for a first version:** `sendmsg` and `recvmsg`, one datagram each, repeated while the socket is ready. Expect the cost of the unbatched rows above. A client's downloads are limited by receiving, where there is no public alternative.

---

## Windows

| Need           | What there is                                                                                                                                                        |
| -------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Segmentation   | [`UDP_SEND_MSG_SIZE`][w-opt] (USO), from [Windows 10 2004][w-uso]; per message as a control message                                                                  |
| Coalescing     | [`UDP_RECV_MAX_COALESCED_SIZE`][w-opt], option from [Windows 10 2004][w-set]; coalescing by cards from [Windows 11 24H2][w-uro]                                      |
| Calls          | `WSASendMsg`, and `WSARecvMsg` through a function pointer asked from the socket                                                                                      |
| ECN            | `IP_RECVECN`, `IPV6_RECVECN`; control types `IP_ECN`, `IPV6_ECN`, two bits only. [No option per socket][r10055], and sending the congestion mark is [refused][w-ecn] |
| Don't fragment | [`IP_DONTFRAGMENT`][ms-df]                                                                                                                                           |
| A refused port | A later receive fails with [`WSAECONNRESET` or a sibling, with the peer's address][ms-reset], also on an unconnected socket                                          |

**Faults others found.** This is the platform where offload is dangerous:

- On ARM64 with the Linux subsystem enabled, `WSARecvMsg` returned coalesced data [**without the segment size**][inden]. QUIC's short packets carry no length, so the datagrams could not be separated and pages did not load. Firefox keeps coalescing off.
- Firefox saw more packet loss with segmentation on, and one report of a driver crash. It is [off there too][inden].
- msquic [disables the hop limit and traffic class features on Server 2022][ms-2022] because of _"Some USO/URO bug"_.
- Wine has [no `IP_RECVECN`][q-wine]. Our Wine runs must treat ECN as optional.

**Rule:** both offloads off in the first version, behind an option. If coalescing is on and a buffer longer than the connection's maximum datagram arrives without a size, discard it and turn coalescing off for the socket.

**Registered I/O** offers pre-registered buffers and queues shared with the kernel, for [_"large numbers of small messages"_][w-rio]. Its control data [covers `IP_PKTINFO` and IPv6 options][w-rioex]; the page lists neither ECN nor segmentation. msquic's user-mode datapath does not use it. We should not either: it is a second I/O model beside completion ports.

---

## Capability table

| Capability            | Linux                 | macOS         | Windows                 | If absent                                       |
| --------------------- | --------------------- | ------------- | ----------------------- | ----------------------------------------------- |
| Send many at once     | GSO                   | No            | USO, off at first       | One operation per datagram                      |
| Receive many at once  | GRO                   | No            | URO, off at first       | One operation per datagram                      |
| ECN read, write       | Yes                   | Yes           | Yes, not under Wine     | [Report no counts][r9000-13.4]; ECN goes unused |
| Local address         | Yes                   | Yes           | Yes                     | Bind one socket per address                     |
| Never fragment        | `PROBE`               | `IP_DONTFRAG` | `IP_DONTFRAGMENT`       | Stay at 1,200 bytes                             |
| Refused port reported | Connected socket      | Not run       | Yes, as a receive error | Handshake timeout                               |
| Choose the thread     | Classic BPF           | Not studied   | Not studied             | One loop reads and hands over                   |
| Kernel pacing         | `SO_TXTIME` with `fq` | Not studied   | Not studied             | Loop timer                                      |

---

## Interface

Control messages stay inside the backend. The caller sees values, and every field has a meaning on every platform.

```d
enum Ecn : ubyte { none = 0, ect1 = 1, ect0 = 2, ce = 3 }

/// One buffer for one peer: a datagram, or several equal ones and a shorter last.
struct OpSendDatagrams
{
    int fd;
    Buf buf;
    SockAddr to;        /// empty on a connected socket
    SockAddr from;      /// empty: the kernel chooses
    ushort segment;     /// 0: the buffer is one datagram
    Ecn ecn;
}

/// What a completion says beside its buffer.
struct DatagramInfo
{
    SockAddr from, to;
    ushort segment;     /// size of all datagrams but the last; the length if there is one
    Ecn ecn;
    bool truncated;     /// bytes are missing: drop the buffer
}

/// What this socket can do, found by trying. Changes when a send fails.
struct DatagramCaps
{
    ushort maxSegments = 1;     /// 1: no segmentation
    uint receiveSize = 1500;    /// 64 KiB when datagrams may arrive joined
    bool ecn, localAddress, dontFragment;
}
```

- **Storage.** The largest control block on a 64-bit Linux needs 88 bytes: 24 for ECN, 40 for an IPv6 address, 24 for the segment size. It goes beside the `msghdr` in [the slot's operand store][eh-store], so no operation allocates.
- **Fallback belongs to the socket, not to QUIC.** When a segmented send fails with `EIO` or `EINVAL`, the backend sets `maxSegments` to 1 and sends the parts one by one from the same buffer. The engine reads `maxSegments` before it fills the next buffer.
- **The buffer stays with the operation** until the completion, as everywhere in `event-horizon`. The engine fills [the next one](./quic.md#recommended-engine-in-d) meanwhile.
- **Received slices are decrypted in place.** Datagrams of one buffer are handled in one pass; then the buffer returns to the ring. The [lent-slice rule](./zero-copy.md#one-interface-for-three-memories) applies unchanged.

---

## Changes to `event-horizon`, in order

1. **Report cut datagrams.** Read `msg_flags` in the `recvFrom` completion and set a flag. Small, and a defect today. Test: 1,200 bytes into 500.
2. **`OpSendDatagrams` and `OpRecvDatagrams` with control messages on Linux** (closes O19 for UDP). ECN, local address, segment size. Test: the cases of `udp-options.d`, which need no privilege.
3. **`openDatagram(config)`**: creates, binds and optionally connects; sets don't-fragment, ECN, packet information and buffer sizes for both families; reads the sizes back; returns `DatagramCaps`. Every platform's options live in this one function.
4. **GSO with the fallback, and GRO with 64 KiB buffers from a ring** shared by the loop's sockets. Test: a payload of 54 numbered datagrams; an injected `EIO`. Gate: `udp-offload.d` at least ten times today's rate.
5. **The same two operations on `kqueue`**: `sendmsg` and `recvmsg` repeated while ready, at most 32 per turn so other sockets are served. Raise `SO_SNDBUF`. Needed before HTTP/3 on macOS.
6. **The same two on completion ports**: `WSASendMsg`, `WSARecvMsg` found per socket, `WSAECONNRESET` mapped to `ECONNREFUSED`, offload off. Test on Windows CI, not only Wine.
7. **Burst pacing on the loop's timer**, in the QUIC engine; the loop needs only a timer finer than a millisecond.
8. **USO and URO behind an option**, with the missing-size rule, after a run on real Windows machines.
9. **For the server: `SO_REUSEPORT` and a classic BPF program** by connection ID.
10. **Later, if measured to pay:** multishot `RECVMSG`, `sendmsg_x`, `SO_TXTIME`.

Steps 1 to 3 decide the interface; 4 gives the speed; 5 and 6 are the platform condition. Nothing before 7 depends on QUIC, so all of it can land and be tested first.

### Open questions

- One socket per connection, or one per loop? We suggest **one connected socket per connection for the client**: refusals are reported, the kernel filters strangers, and [connections are harder to link][inden]. The price is a descriptor and a port each.
- 64 or fewer segments? We suggest a limit of ten for the public network, from pacing, and the kernel's limit only where a caller asks.

## Claims that do not hold

- _"`sendmmsg` solves the system call problem."_ It solves that problem, and the problem is worth 18%.
- _"A segmented send holds at most 64 datagrams."_ Not since the limit became 128; the byte limit usually comes first.
- _"`SO_TXTIME` gives kernel pacing."_ Only with a queue that supports it, and its absence is silent.

## Not verified

- Every statement about macOS and Windows comes from source, documents or others' reports.
- The offload gain on a real card, in either direction.
- When Linux raised the segment limit from 64 to 128.
- Whether `sendmsg_x` rejects control messages, as its header says; quinn's code passes them through the same path.
- USO through registered I/O: Microsoft's pages do not mention it.
- IPv6 variants of the Linux options, apart from their names in the implementations.

## Sources

Linux and xnu at the commits above; quinn-udp and msquic sources; Microsoft Learn; Apple's developer documentation; RFC 9000, 9002 and 10055; [de Bruijn and Dumazet][gso-paper]; [Kempf et al.][quicsteps]; [Inden][inden].

<!-- References -->

[x-off]: ./io-experiments/udp-offload.d
[x-opt]: ./io-experiments/udp-options.d
[lnx]: https://github.com/torvalds/linux/tree/7d0a66e4bb9081d75c82ec4957c50034cb0ea449
[xnu]: https://github.com/apple-oss-distributions/xnu/tree/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea
[quinn]: https://github.com/quinn-rs/quinn/tree/72f03d46210409be84d57368461779e8e5e80e9a/quinn-udp
[msquic]: https://github.com/microsoft/msquic/tree/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform
[eh]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon
[eh-recv]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/loop.d#L963-L977
[eh-store]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/op.d#L549-L577
[k-maxseg]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/linux/udp.h#L133
[k-gro]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/udp_offload.c#L698
[k-txtime]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/core/sock.c#L3007-L3013
[k-pmtu]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/uapi/linux/in.h#L136-L148
[k-rmem]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/core/sock.c#L1367
[k-out]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/uapi/linux/io_uring.h#L985-L990
[q-eio]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-udp/src/unix.rs#L559-L592
[q-apple]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-udp/src/unix.rs#L491-L495
[q-wine]: https://github.com/quinn-rs/quinn/blob/72f03d46210409be84d57368461779e8e5e80e9a/quinn-udp/src/windows.rs#L34
[ms-probe]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform/datapath_linux.c#L87-L186
[ms-cbpf]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform/datapath_linux.c#L195-L236
[ms-ring]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform/datapath_iouring.c#L1228-L1231
[ms-2022]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform/datapath_winuser.c#L579-L587
[ms-df]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform/datapath_winuser.c#L1486
[ms-reset]: https://github.com/microsoft/msquic/blob/26aef1155cc92466bd1d9e462343737dc1dcb36a/src/platform/datapath_winuser.c#L3132-L3149
[x-in]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/netinet/in.h#L444-L447
[x-hdr]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/sys/socket_private.h#L774-L835
[x-fast]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/kern/uipc_syscalls.c#L1896-L1909
[x-max]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/kern/uipc_syscalls.c#L189-L197
[ap-quic]: https://developer.apple.com/documentation/network/nwprotocolquic
[ap-batch]: https://developer.apple.com/documentation/network/nwconnection/batch(_:)
[ap-choose]: https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api
[w-opt]: https://learn.microsoft.com/en-us/windows/win32/winsock/ipproto-udp-socket-options
[w-uso]: https://learn.microsoft.com/en-us/windows-hardware/drivers/network/udp-segmentation-offload-uso-
[w-uro]: https://learn.microsoft.com/en-us/windows-hardware/drivers/network/udp-rsc-offload
[w-set]: https://learn.microsoft.com/en-us/windows/win32/api/ws2tcpip/nf-ws2tcpip-wsasetudprecvmaxcoalescedsize
[w-ecn]: https://learn.microsoft.com/en-us/windows/win32/winsock/winsock-ecn
[w-rio]: https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-server-2012-r2-and-2012/hh997032(v=ws.11)
[w-rioex]: https://learn.microsoft.com/en-us/windows/win32/api/mswsock/nc-mswsock-lpfn_riosendex
[r9000-13.4]: https://www.rfc-editor.org/rfc/rfc9000#section-13.4.1
[r9000-14]: https://www.rfc-editor.org/rfc/rfc9000#section-14
[r9000-14.3]: https://www.rfc-editor.org/rfc/rfc9000#section-14.3
[r9002-7.7]: https://www.rfc-editor.org/rfc/rfc9002#section-7.7
[r10055]: https://www.rfc-editor.org/rfc/rfc10055
[gso-paper]: http://vger.kernel.org/lpc_net2018_talks/willemdebruijn-lpc2018-udpgso-paper-DRAFT-1.pdf
[quicsteps]: https://arxiv.org/abs/2505.09222
[cf]: https://blog.cloudflare.com/accelerating-udp-packet-transmission-for-quic/
[inden]: https://max-inden.de/post/fast-udp-io-in-firefox/
[inden-slides]: https://www.ce.cit.tum.de/fileadmin/w00cgn/cm/mir-2025/talks/2025-inden-talk-fast-udp.pdf
