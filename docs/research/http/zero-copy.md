# Zero copy and lent buffers

How `io_uring` sends and receives without copying, which HTTP paths can use it, and one receiving interface for `sparkles:event-horizon` that serves an owned buffer, a kernel buffer ring and a zero-copy receive area.

| Field              | Value                                                                                                                                                                    |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Kernel source read | v6.18 [`7d0a66e4bb90`][lnx]; changes up to 7.4-rc7 [`f69035c81d74`][lnx-m]                                                                                               |
| Kernels run        | 6.18.26 on the host, 6.18.26 and 7.3 as root in QEMU                                                                                                                     |
| Experiments        | [`send-zc.d`][x-send], [`recv-buffers.d`][x-recv], [`zcrx.d`][x-zcrx], [`lent-slices.d`][x-lent], [`file-send.d`][x-file], [`run-in-vm.d`][x-vm]                         |
| Hardware missing   | A network card that can place payloads in user memory. No byte was received without a copy                                                                               |
| Extends            | [Kernel I/O](./kernel-io.md), which has thresholds, version table and `splice`; [TLS](./tls.md#kernel-tls-and-io-uring), which has kernel TLS; [`io_uring` features][af] |

**Last reviewed:** December 31, 2026

---

## Overview

### The answer in short

1. **With TLS in user space, zero-copy receive saves nothing.** The ciphertext lands in the area without a copy, and libssl then copies it into its own record buffer. The kernel refuses to combine the feature with kernel TLS, and it has no form for UDP.
2. **It pays for one HTTP path: large cleartext bodies**, on a dedicated network card queue, prepared by an administrator. The program needs `CAP_NET_ADMIN` in the initial namespace, checked before anything else.
3. **`SEND_ZC` pays for large cleartext bodies on a real card.** Over loopback it cost 12% to 51% more, across two runs, than a plain send at every size. On a kernel TLS socket it fails. Its second completion, not its result, says when the buffer is free, **also after an error**.
4. **A buffer ring saves memory, not time.** An idle connection holds nothing. Use it **single shot**: a multishot receive lets a peer that sends one byte at a time pin one whole buffer per byte.
5. **One interface covers all three memories.** A prototype runs one consumer over an owned buffer, a ring and a zero-copy area, and stops the sender when the consumer stops. The settled rule holds: a slice lives until the next read, without a reference count.
6. **CI can prove the protocol, not the placement.** A virtual machine with Linux 7.1 or later runs the whole receive protocol in a copying mode, and an emulated card shows `SEND_ZC` not copying. No emulated card can show a zero-copy receive.

### What a copy costs

On this machine (Ryzen 9 7940HX, one pinned thread, best of seven or nine):

| Work                                               | Rate          |
| -------------------------------------------------- | ------------- |
| Receive 1 MiB into buffers that stay in the cache  | about 29 GB/s |
| The same into a 64 MiB ring, each buffer cold      | about 13 GB/s |
| AES-128-GCM, 16 KiB records, `openssl speed` 3.5.9 | 14.5 GB/s     |
| AES-128-GCM, 1,200-byte packets                    | 5.9 GB/s      |

The copy is real, but it costs at most about as much as one decryption. A plan that removes the copy and keeps the decryption gains half at best. And a copy into warm memory leaves the data in the cache for whoever parses it next; a card that writes to memory does not necessarily do that.

---

## Sending without a copy

### The contract

`SEND_ZC` posts two completions. The first carries the result and `IORING_CQE_F_MORE`. The second carries `IORING_CQE_F_NOTIF` and means that the kernel has let go of the pages. We ran every case ([`send-zc.d`][x-send]):

| Case                                          | First completion           | Second                    |
| --------------------------------------------- | -------------------------- | ------------------------- |
| 16 KiB, the peer has read nothing             | 16384, more to come        | copied, after about 30 µs |
| 64 KiB into a full connection, then cancelled | `ECANCELED`, more to come  | yes                       |
| The peer has closed                           | `EPIPE`, more to come      | yes                       |
| A Unix socket                                 | `EOPNOTSUPP`, more to come | yes                       |
| A TCP socket with the kernel TLS layer        | `EOPNOTSUPP`, more to come | yes                       |
| A 1,200-byte datagram                         | 1200, more to come         | copied                    |

**The rule: `F_MORE` on the result says whether the buffer is still held; the result does not.** A program that frees the buffer on an error frees memory the kernel may still read. The [preparation step][k-szc-prep] allocates the notification before anything can fail, so failures carry one too. `IOSQE_CQE_SKIP_SUCCESS` is [rejected][k-szc-prep].

With `IORING_SEND_ZC_REPORT_USAGE` the second completion's `res` has the bit [`IORING_NOTIF_USAGE_ZC_COPIED`][k-uapi-notif] set when any part was copied. The kernel's comment asks to treat it _"as a flag, all other bits of cqe.res should be treated as reserved!"_ [The kernel also reports "copied"][k-notif] when nothing was sent.

### When the pages are really used

| Path                                       | Copied?     | Evidence                                                                               |
| ------------------------------------------ | ----------- | -------------------------------------------------------------------------------------- |
| Loopback                                   | Always      | [`skb_orphan_frags_rx`][k-orphan] copies before local delivery                         |
| A card without scatter/gather              | Always      | [`tcp_sendmsg_locked`][k-tcp-sg] keeps the pages only with `NETIF_F_SG`                |
| QEMU's virtio-net on user networking       | 64 of 64    | Measured, 64 KiB sends                                                                 |
| QEMU's `e1000e`                            | **0 of 64** | Measured. The buffer came back up to 0.5 ms after the result                           |
| A TCP socket with any upper layer attached | Refused     | [`tcp_set_ulp`][k-ulp] clears `SOCK_SUPPORT_ZC`; [the send checks it first][k-szc-sup] |

The last row corrects a common explanation. The send does not reach `tls_sw_sendmsg`: the capability is gone as soon as the TLS layer is attached, so it also fails with keys in the card.

### What it costs where it cannot help

Nanoseconds per send over loopback, best of nine, both ends on one CPU, the receiver discarding:

| Bytes   | `SEND` | `SEND_ZC` | `SEND_ZC`, registered buffer |
| ------- | ------ | --------- | ---------------------------- |
| 1,024   | 7,073  | 8,462     | 8,244                        |
| 4,096   | 7,258  | 8,390     | 8,116                        |
| 16,384  | 7,252  | 9,251     | 8,974                        |
| 65,536  | 11,782 | 16,885    | 16,235                       |
| 262,144 | 32,493 | 44,123    | 41,784                       |

A second run gave the same picture, up to 51% dearer at 262,144 bytes. A benchmark on loopback always shows a loss. Published thresholds on real cards are in [Kernel I/O](./kernel-io.md#sending). They disagree by a factor of ten, so ours must be a setting with a safe default: **off below 16 KiB, and off for a connection once two notifications in a row say "copied"**. That rule needs no knowledge of the card.

### The rule for `event-horizon` (O6)

The loop's slot completes [when a completion lacks `F_MORE`][eh-final], and only then [moves the buffer out][eh-move]. With `SEND_ZC` the callback would run at the result without the buffer, and again at the notification, whose `res` is not a byte count. What is needed:

- The slot keeps the buffer until the final completion, as now, and stores the first completion's result.
- The fiber wakes at the **result**, because bytes accepted is what flow control needs. The buffer returns to its pool at the notification without waking anyone. The [`detached`][eh-slot] state already does the second half.
- `send` that takes a `Buf` by move and gives it back waits for the notification. `sendAndRelease`, which keeps the buffer, does not. HTTP bodies use the second.
- A cancelled or failed send follows the same path. No case frees early.
- Loop shutdown must wait for notifications. A peer that stops acknowledging delays them until TCP gives up, so close the socket first.

Unregistered pages are [charged against the memory lock limit][k-szc-prep] while in flight. Registered buffers avoid that and are faster in every row above.

---

## Receiving into a buffer the kernel picks

A provided buffer ring is shared memory with one producer, us, and one consumer, the kernel. Returning a buffer is a store. [Kernel I/O](./kernel-io.md#receiving-multishot-and-shared-buffers) has the version table; this section has what we measured ([`recv-buffers.d`][x-recv]), best of seven:

| Form                                   | 64 connections, 100 bytes each | 1 MiB in 16 KiB buffers | 1 MiB in 256 KiB buffers |
| -------------------------------------- | ------------------------------ | ----------------------- | ------------------------ |
| `recv(2)`, one buffer                  | 32.7 µs                        | 64.0 µs                 | 36.2 µs                  |
| `RECV`, a buffer per connection        | **21.9 µs**                    | 81.9 µs                 | 38.3 µs                  |
| `RECV`, buffer from the ring           | 25.3 µs                        | 90.1 µs                 | 79.1 µs                  |
| Multishot                              | 24.4 µs                        | 57.7 µs                 | 78.4 µs                  |
| Multishot with bundles                 | 25.4 µs                        | 39.5 µs                 | 83.0 µs                  |
| Multishot, incremental, 256 KiB blocks | 24.4 µs                        | 38.4 µs                 | 38.3 µs                  |

- **For small messages the ring is no faster** than a buffer per connection. What it saves is 4 KiB or more for every connection that waits.
- **Large bodies want large buffers, not a mechanism.** One owned 256 KiB buffer matches bundles and incremental consumption.
- **A large ring is slow.** The ring is a queue, so every buffer is used before any is used again. 256 buffers of 256 KiB are 64 MiB, more than the cache, and the same copy takes twice as long. Keep the whole ring inside the last-level cache: 256 buffers of 16 KiB per loop is a good start.

### Incremental consumption

With `IOU_PBUF_RING_INC` the kernel [advances the address and length in place][k-inc] and leaves the buffer at the head of the ring until it is empty. [`IORING_CQE_F_BUF_MORE`][k-uapi-more] marks every completion but the last. Slices from many connections then share one block, and the block returns only when the last slice is dead. That requires a count per block, and one slow reader holds the whole block. It is the wrong shape for "no reference count". It fits a ring that serves a single bulk connection.

### When buffers are not returned

Four 4 KiB buffers and an application that keeps them: four completions, then `ENOBUFS` with `F_MORE` clear. The receive has ended; the connection has not. The sender got 2,665 KiB accepted into the two socket buffers and then waited. After the buffers went back and the receive was submitted again, every byte arrived in order.

With only four buffers the stream needed 171 submissions, one per 16 KiB: the kernel empties the ring faster than the application can refill it. `ENOBUFS` is therefore ordinary under load. **It must never reach the caller**; it means "submit again when something came back".

### Backpressure (O16)

The open issue leans towards a bounded queue that cancels and re-arms. Two other facts change the choice:

- **A byte limit replaces the cancellation.** Since 6.17, [`sqe->optlen`][k-mshot] ends a multishot receive by itself. With a limit of 10,000 and 4 KiB buffers we got 4096, 4096 and a final 4096: it stops at the buffer that crosses the limit.
- **Bytes do not bound buffers.** Twelve single bytes, sent apart and never read, made a multishot receive hold **twelve** 16 KiB buffers. A single-shot receive held one. A 64 KiB window in bytes could pin 65,536 buffers.

So HTTP receives should be **single shot with buffer selection, submitted when the consumer asks**. A connection then holds at most one buffer, there is no queue, and nothing needs cancelling when a reader stops. The price measured above is 15 ns per message. If a multishot form is wanted for other users, the limit must count completions, not bytes.

A cancelled multishot receive can still have completions with buffers in the ring; the loop must return those buffers. Entering the ring decides which side wins: bytes not yet picked up stay in the socket, bytes already picked up arrive before the `ECANCELED`.

---

## Zero-copy receive

### How it works

One receive queue of a network card is given over to a ring. The card puts headers in kernel memory and payloads in an **area** of user memory. TCP runs as usual on the headers. A completion names an offset and a length in the area. The buffer goes back through a **refill queue**: shared memory again, read by the card's driver when it needs pages, without a system call ([kernel document][k-doc]).

```c
struct io_uring_zcrx_ifq_reg {      /* IORING_REGISTER_ZCRX_IFQ, v6.18 */
    __u32 if_idx;                   /* interface */
    __u32 if_rxq;                   /* its receive queue */
    __u32 rq_entries;               /* refill queue, rounded up to a power of two */
    __u32 flags;
    __u64 area_ptr;                 /* -> {addr, len, rq_area_token, flags, dmabuf_fd} */
    __u64 region_ptr;               /* -> memory for the refill queue */
    struct io_uring_zcrx_offsets offsets;   /* out: head, tail, rqes in that region */
    __u32 zcrx_id;                  /* out: goes into sqe->zcrx_ifq_idx */
    ...
};
struct io_uring_zcrx_rqe { __u64 off; __u32 len; __u32 __pad; };   /* a returned buffer */
struct io_uring_zcrx_cqe { __u64 off; __u64 __pad; };              /* second half of the CQE */
```

These are from [the v6.18 header][k-uapi-zcrx]. The refill entry's `off` is the completion's offset, with the area bits replaced by `rq_area_token`. Each completion holds one reference to its page-sized chunk, however few bytes it names, and must be returned once.

The ring needs `SINGLE_ISSUER`, `DEFER_TASKRUN` and [`CQE32` or `CQE_MIXED`][k-reg]. `event-horizon`'s exclusive mode [has the first two][eh-setup]. `CQE_MIXED` (6.18) doubles only the completions that need it; `CQE32` doubles all.

### What the kernel demands, in order

| Check                                                            | Error                  | Our run                                                             |
| ---------------------------------------------------------------- | ---------------------- | ------------------------------------------------------------------- |
| [`capable(CAP_NET_ADMIN)`][k-reg], in the initial user namespace | `EPERM`                | Unprivileged, and as root of a new user and network namespace       |
| Ring flags                                                       | `EINVAL`               | As root, 6.18.26 and 7.3                                            |
| [The device exists][k-reg] and its queue has a DMA device        | `ENODEV`, `EOPNOTSUPP` | `lo`, `virtio_net`, `e1000e`, `veth`, `netdevsim`: all `EOPNOTSUPP` |
| [The driver manages single queues][k-mp]                         | `EOPNOTSUPP`           | Not reached                                                         |
| [Header/data split on, threshold 0][k-mp]                        | `EINVAL`               | Not reached                                                         |
| [No XDP program, no other owner of the queue][k-mp]              | `EEXIST`, `EBUSY`      | Not reached                                                         |

This is what the host answers an ordinary user, whatever the interface and the flags: **`errno 1, Operation not permitted`**. The kernel comment gives the reason: _"It can observe data destined for sockets of other tasks."_ The capability of a container's own namespace is not enough. Importing a queue another process exported [needs it too][m-reg], so a privileged helper cannot stand in. The check happens only at registration: a server can hold the capability at start and drop it.

The split, the flow steering and the queue count are _"done out of band"_: four `ethtool` commands in [the document][k-doc-nic]. Flows for other programs must be steered away, or their payloads land in our area.

**Cards.** In v6.18 five drivers implement the queue operations: [`bnxt`][k-bnxt] (Broadcom), [`mlx5`][k-mlx5] (Nvidia), [`gve`][k-gve] (Google Cloud), [`fbnic`][k-fbnic] (Meta) and the test device `netdevsim`. 7.4-rc7 adds [`netkit`][m-netkit], which leases a queue of a real card to a container. The machine we used has `r8169` and `r8152` cards, which cannot do it. Neither can any card in the list of QEMU 10's `-device help`.

### Receiving

`RECV_ZC` [accepts only multishot, no message flags, and TCP][k-rzc]. Its `len` is a byte limit. We ran it on 7.3 in the mode without a device ([`zcrx.d`][x-zcrx]):

| Event                              | What the program sees                                            |
| ---------------------------------- | ---------------------------------------------------------------- |
| Data                               | Completions of 18 to 4,096 bytes, `F_MORE` set: 4 MiB took 1,092 |
| The byte limit                     | A final completion with 0                                        |
| The peer closes                    | A final completion with 0. **The same**, so count the bytes      |
| The completion queue is full       | `ENOSPC`, final: 26 times in 4 MiB with room for 32 completions  |
| The area is empty                  | `ENOMEM`, final                                                  |
| Cancelled                          | `ECANCELED`                                                      |
| Single shot, or a UDP socket       | `EINVAL`, `EPROTONOSUPPORT`                                      |
| Kernel TLS receiving on the socket | `EPROTONOSUPPORT`; transmitting only is accepted                 |

`ENOSPC` and `ENOMEM` are, like `ENOBUFS`, reasons to submit again. After both, all bytes arrived in order.

**A payload that did not come through the card's queue is copied into the area.** So a registered queue works for every TCP connection of the ring, also loopback. A program needs one receive path, and [the kernel counts the copies][m-uapi] from 7.2 on.

**There is no way back to `recv`.** The pages the card wrote are marked unreadable for the kernel, and [an ordinary receive returns `EFAULT`][k-efault]. In our copying mode a `recv` before and after `RECV_ZC` worked, which would mislead a test. A connection on such a queue uses `RECV_ZC` from the first byte to the last, the request head included.

### When the application does not return buffers

Keeping every completion ended the receive with `ENOMEM` after about 60 buffers of an area of 128 pages; the others were already in the refill queue, unread. Returning the rest was not enough on 7.3: with 128 unread refill entries the kernel still said `ENOMEM`, until a [`ZCRX_CTRL_FLUSH_RQ`][m-uapi] call. 7.4-rc7 [flushes by itself][m-selfflush] in that case.

The worse case needs a real card and is read from the source, not run. Unread payload sits in the socket's receive queue and **holds area pages**. When the area is empty, the card has nowhere to write and drops packets for **every connection on the queue**. The author of the feature describes the same: _"the allocation failures occur asynchronously from the socket processing and CQE delivery path"_, and _"the packet drop can have a cascading effect"_ ([Begunkov, Netdev 0x1A][zcrx-paper]). One client that does not read can stall the others.

That makes the receive buffer of each socket part of the area's size:

```text
area ≥ card ring × 4 KiB + connections × (SO_RCVBUF + unconsumed window)
```

Without `SO_RCVBUF` the kernel grows that buffer up to the third value of `tcp_rmem`, 32 MiB on this host. Our sender got 2.5 to 3 MiB into the two socket buffers of a connection whose reader had stopped.

### Sharing, and what came later

| Linux | Change                                                                                                |
| ----- | ----------------------------------------------------------------------------------------------------- |
| 6.15  | First version                                                                                         |
| 6.16  | Areas in device memory (dma-buf)                                                                      |
| 6.19  | `ZCRX_CTRL_FLUSH_RQ`; `ZCRX_CTRL_EXPORT` and `ZCRX_REG_IMPORT` share one queue and area between rings |
| 7.0   | `rx_buf_len`: chunks larger than a page, if the card can                                              |
| 7.1   | [`ZCRX_REG_NODEV`][v71-nodev]: no device, everything copied                                           |
| 7.2   | Events for an empty area and for copies; [statistics][m-uapi]                                         |
| 7.3   | `ZCRX_CTRL_ADD_AREA`: more memory at run time                                                         |

Versions are from [the author's paper][zcrx-paper] and from comparing the headers at each tag. Sharing worked in our run: a second ring imported the queue and received into the first ring's area. There is still one refill queue, so rings on different threads need a lock around it.

**Security record.** [CVE-2026-43121][cve-1], a double free with an out-of-bounds write, was fixed in 6.18.16 and 6.19.6. [CVE-2026-43174][cve-2] was fixed in 6.19.6; its entry names no fixed 6.18 release. [CVE-2026-45995][cve-3] was fixed in 7.0.4. A loop that offers the feature should require 7.1 or later, which the self-test below needs anyway.

### Published gains

| Source                                     | Result                                                                                   | Conditions                                                                              |
| ------------------------------------------ | ---------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| [Patch series, version 13][lwn-zcrx], 2025 | 82.2 → 116.2 Gbit/s against `epoll` (+41%); 62.6 → 80.9 on one shared core (+29%)        | One flow, 200 Gbit/s Broadcom card, MTU 4 KiB. Not compared with `TCP_ZEROCOPY_RECEIVE` |
| [Begunkov][zcrx-paper], 2026               | 32 KiB chunks: 40% less CPU than 4 KiB                                                   | One stream at the card's limit, MTU 9,000, hardware coalescing                          |
| The same                                   | Throughput per CPU up to twofold lower when driver and application are on different CPUs | The queue's interrupt must be on the loop's CPU                                         |

All are one bulk stream in cleartext. The paper itself warns that efficacy _"decreases as the number of active connections and overall networking noise grow"_. We found no measurement of an HTTP server.

---

## What can be tested without the card

| Subject                                                | Where                                   | What it proves                                                             |
| ------------------------------------------------------ | --------------------------------------- | -------------------------------------------------------------------------- |
| Refusal and fallback                                   | Any CI machine, no privilege            | `EPERM` leads to the ordinary path                                         |
| Area, refill queue, limits, exhaustion, end, import    | VM, Linux ≥ 7.1, root, `ZCRX_REG_NODEV` | Our side of the protocol, byte for byte. All data is copied by the kernel  |
| `SEND_ZC` with pages in flight                         | VM with an `e1000e` card                | The kernel really holds the buffer after the result, here for up to 0.5 ms |
| Kernel TLS with both                                   | VM with the `tls` module                | The refusals above                                                         |
| Payload placed by a card; drops when the area is empty | **Nowhere in CI**                       | `veth`, virtio and QEMU's cards lack the queue operations                  |
| `netdevsim`                                            | Not on 7.3 (`EOPNOTSUPP`)               | In 7.4-rc7 its page pool [accepts such memory][m-nsim]; we did not run it  |
| The kernel's own [test][m-selftest]                    | A supported card and a second machine   | Everything                                                                 |

The VM run takes four seconds with KVM: a kernel, a static busybox and the program in an initial RAM disk, no root on the host. GitHub's Linux runners would need `/dev/kvm`; we did not check ours. **What stays unproven must be said in the documentation**: until someone runs the kernel's test setup with our loop, zero-copy receive is an experimental option.

---

## Which HTTP paths become zero copy

| Path                          | Send                                                                                                         | Receive                                                                                                 |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------- |
| HTTP/1.1 cleartext            | **Yes**: `SEND_ZC` for large bodies; `sendfile` for files                                                    | **Yes**, `Content-Length` bodies; chunk headers split the slices                                        |
| HTTP/2 cleartext              | Yes, with frame headers between pieces of at most the frame size                                             | Yes; a 16 KiB frame arrives as four slices or more, about a dozen if each 1,500-byte packet lands alone |
| HTTPS, user-space TLS         | One of two: the ciphertext buffer can go out with `SEND_ZC`. Records are at most 16 KiB, below our threshold | **No gain.** libssl [copies the ciphertext][tls-copy] into its record buffer, then the plaintext out    |
| HTTPS, kernel TLS in software | `SEND_ZC` refused; `sendfile` reads the page cache and encrypts into new pages, one pass                     | `RECV_ZC` refused; the kernel can [decrypt into the caller's buffer][k-tlsdoc], one pass                |
| HTTPS, TLS in the card        | `sendfile` without a copy, with [`TLS_TX_ZEROCOPY_RO`][k-tlsdoc]                                             | `RECV_ZC` refused                                                                                       |
| HTTP/3                        | `SEND_ZC` works on UDP; every packet was just encrypted into a warm buffer                                   | **Impossible**: TCP only                                                                                |

**Where the wish does not pay, plainly:** a client to the public web speaks HTTPS or HTTP/3 and gains nothing from zero-copy receive. Neither does a server that terminates TLS itself. The gain is confined to cleartext behind a proxy or inside a data centre, with bodies far above 16 KiB, on four families of cards. Google's 2018 study of UDP found [2% from zero-copy sends with segmentation offload, and 13% when the buffers were cold][gso-paper]. It warns that data just encrypted may be warm, and adds that it saw gains with encryption too, where packets wait between encryption and sending.

What pays for **every** path is smaller: no buffer for an idle connection, one owned buffer per large body that the caller reads in place, and decrypting in place. For user-space TLS that means a library that takes ciphertext where it lies; libssl does not ([TLS](./tls.md#open-questions)).

### Files

One cached file (`memfd`) to a cleartext connection, receiver discarding, best of nine ([`file-send.d`][x-file]):

| Way                                | 64 KiB      | 4 MiB      | CPU, 4 MiB |
| ---------------------------------- | ----------- | ---------- | ---------- |
| `pread` and `send`, 64 KiB pieces  | 14.1 µs     | 689 µs     | 584 µs     |
| **`sendfile(2)`**                  | **11.7 µs** | **364 µs** | **257 µs** |
| Two linked `SPLICE` through a pipe | 28.4 µs     | 1,809 µs   | 1,518 µs   |
| `READ_FIXED`, then `SEND_ZC`       | 28.0 µs     | 1,817 µs   | 1,266 µs   |

The ring's splice is the slowest way, because [each one goes to a worker thread](./kernel-io.md#splice-and-sendfile). `SEND_ZC` is penalised by loopback here. `sendfile` on a non-blocking socket, called from the loop for cached files, was half the cost for large files; a file not in the page cache would block the loop, so this belongs on the blocking pool unless the read is known to be cached. [Static files](./static-files.md#sending) decides the use.

---

## One interface for three memories

The proposal below was tried ([`lent-slices.d`][x-lent]). The same consumer read 4 MiB from each memory, checked every byte, and paused once. The sender stopped 2.5 to 3 MiB ahead each time, which is the socket buffers and nothing of ours.

```d
/// Where the next bytes land. Chosen when the connection opens.
enum Landing : ubyte { owned, ring, area }

/// The receiving half of one connection. One fiber uses it.
struct Receiver
{
    @disable this(this);

    /// The next bytes, in order; empty at the end of the stream. Ends the life of
    /// the slice returned before, then parks until something arrives.
    IoResult!(const(ubyte)[]) next() return;

    /// Gives the last slice back now: the caller will not read for a while.
    void release();

    /// The last `unconsumed` bytes and what follows them, as one slice. Copies, into
    /// a buffer of at most `limit` bytes. For a head that spans two pieces.
    IoResult!(const(ubyte)[]) extend(size_t unconsumed, size_t limit) return;

    /// Receives the rest of a large body into the caller's own buffer.
    BufResult!Buf into(Buf buffer);

    /// Takes the last slice out of the rule. It returns to its origin when the `Buf` dies.
    Buf detach();
}
```

| Question                 | Owned                                      | Ring                                         | Area                                                                    |
| ------------------------ | ------------------------------------------ | -------------------------------------------- | ----------------------------------------------------------------------- |
| Buffer goes back         | At the next call; reused by the connection | At the next call: one store                  | At the next call: one store in the refill queue                         |
| An idle connection holds | One buffer                                 | Nothing                                      | Nothing                                                                 |
| The caller stops reading | No receive is outstanding                  | No receive is outstanding, one buffer held   | The receive stops at its byte limit; unread payload fills the area      |
| What bounds memory       | Connections × buffer                       | Ring size; at most one buffer per connection | Area size, if `SO_RCVBUF` is set; otherwise one slow reader affects all |
| Memory runs out          | Cannot                                     | `ENOBUFS`: wait for a return, submit again   | `ENOMEM` or `ENOSPC`: flush, submit again                               |
| `into`                   | A plain receive                            | A plain receive                              | A copy by us; an ordinary receive is refused                            |

**The lifetime rule holds.** Each memory returns a buffer with one store, and one connection has one slice at a time. There is no count, because `detach` moves the obligation instead of sharing it. The kernel's own per-chunk count exists because a chunk can be named by several completions; we return once per completion and never see it.

**What the compiler checks.** With `-preview=dip1000`, `next() return` ties the slice to the receiver: storing it in a global or returning it from a function with a local receiver does not compile. The experiment asserts both. `return scope` is not enough: it lets the slice escape. **Using a slice after the next call compiles.** The defence is to fill returned memory with `0xDD` in `debug` builds before it goes back, which works for all three memories because all three are ours.

**`Buf` needs one new origin.** It already knows [pool, registered and ring-leased memory][eh-origin] and [recycles by origin][eh-recycle]. An `area` origin stores the completion's offset.

**Other systems.** `kqueue` has only `owned`: when the socket is readable, take a buffer from the pool, `recv` without waiting, and return the buffer at the next call. An idle connection then holds nothing, as with a ring, because `kqueue` reports readiness. Completion ports need the buffer at submission; the common remedy is a receive of zero bytes that completes when data waits, then a real one. We have not tried it. `Landing` is a request: a backend that cannot do it answers with `owned`, and the caller's code does not change.

**Under TLS** the slice is plaintext from the engine, and `Receiver` feeds the engine. A ring buffer is then held only while its ciphertext is copied into libssl, so a small ring serves many connections.

---

## Recommendations

1. Build `Receiver` with `owned` and `ring`, single shot, first. All platforms, all protocols over TCP, no privilege.
2. Return `ENOBUFS`, `ENOMEM` and `ENOSPC` to the loop, never to the caller, and count them.
3. Add `SEND_ZC` as a send that keeps its buffer, for cleartext bodies of 16 KiB and more, with the "two copies in a row" switch. Test in a VM with `e1000e`.
4. Add the area last, behind an explicit option that names the interface and queue, on Linux 7.1 and later. Set `SO_RCVBUF`. Test with `ZCRX_REG_NODEV` in a VM. Call it experimental until it has run on a card.
5. Do not build on `IOU_PBUF_RING_INC`, bundles or unlimited multishot receives for HTTP.

### Open questions

- Who holds `CAP_NET_ADMIN`? We suggest a service unit with the ambient capability, dropped after registration.
- One queue per loop, or one shared by all? We suggest one per loop: the paper's twofold loss comes from crossing CPUs, and a shared refill queue needs a lock.
- May `sendfile` run on the loop for cached files? `preadv2` with `RWF_NOWAIT` can tell, at the price of a call. Not measured.

## Not verified

- Zero-copy placement, header/data split, steering, packet drops and `rx_buf_len`: no card.
- `RECV_ZC` on any kernel with a device. The error table comes from the copying mode.
- The return of `EFAULT` for `recv` on card-written pages: read in the source only.
- Whether a card's write leaves the payload in the cache.
- Zero-byte receives on completion ports.
- `SEND_ZC` on a physical network. The `e1000e` result proves that the pages were used, not that it is faster.

## Sources

Kernel source at the two commits above; the UAPI headers at the tags v6.16, v6.18, v6.19 and v7.0 to v7.3; [the kernel document][k-doc]; [Begunkov's paper][zcrx-paper]; [the version 13 cover letter][lwn-zcrx]; [de Bruijn and Dumazet][gso-paper]; NVD entries; our experiments in `io-experiments/`.

<!-- References -->

[x-send]: ./io-experiments/send-zc.d
[x-recv]: ./io-experiments/recv-buffers.d
[x-zcrx]: ./io-experiments/zcrx.d
[x-lent]: ./io-experiments/lent-slices.d
[x-file]: ./io-experiments/file-send.d
[x-vm]: ./io-experiments/run-in-vm.d
[af]: ../async-io/io-uring/features.md
[tls-copy]: ./tls.md#the-interface-three-ways-to-feed-libssl
[lnx]: https://github.com/torvalds/linux/tree/7d0a66e4bb9081d75c82ec4957c50034cb0ea449
[lnx-m]: https://github.com/torvalds/linux/tree/f69035c81d74357401522b7e4275fa6d7f482a85
[k-szc-prep]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L1323-L1389
[k-szc-sup]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L1463-L1466
[k-uapi-notif]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/uapi/linux/io_uring.h#L416-L423
[k-uapi-more]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/uapi/linux/io_uring.h#L492-L500
[k-uapi-zcrx]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/uapi/linux/io_uring.h#L1018-L1071
[k-notif]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/notif.c#L28-L29
[k-orphan]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/linux/skbuff.h#L3402-L3408
[k-tcp-sg]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/tcp.c#L1102-L1106
[k-ulp]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/tcp_ulp.c#L139-L140
[k-inc]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/kbuf.c#L35-L56
[k-mshot]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L799-L816
[k-reg]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/zcrx.c#L555-L613
[k-mp]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/core/netdev_rx_queue.c#L99-L147
[k-rzc]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L1241-L1268
[k-efault]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/tcp.c#L2822-L2840
[k-doc]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/iou-zcrx.rst
[k-doc-nic]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/iou-zcrx.rst#L44-L66
[k-tlsdoc]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/tls.rst#L254-L281
[k-bnxt]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/drivers/net/ethernet/broadcom/bnxt/bnxt.c#L16172-L16178
[k-mlx5]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/drivers/net/ethernet/mellanox/mlx5/core/en_main.c#L5686-L5693
[k-gve]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/drivers/net/ethernet/google/gve/gve_main.c#L2655-L2661
[k-fbnic]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/drivers/net/ethernet/meta/fbnic/fbnic_txrx.c#L2904-L2910
[m-reg]: https://github.com/torvalds/linux/blob/f69035c81d74357401522b7e4275fa6d7f482a85/io_uring/zcrx.c#L973-L993
[m-netkit]: https://github.com/torvalds/linux/blob/f69035c81d74357401522b7e4275fa6d7f482a85/drivers/net/netkit.c#L394
[m-nsim]: https://github.com/torvalds/linux/blob/f69035c81d74357401522b7e4275fa6d7f482a85/drivers/net/netdevsim/netdev.c#L434-L456
[m-uapi]: https://github.com/torvalds/linux/blob/f69035c81d74357401522b7e4275fa6d7f482a85/include/uapi/linux/io_uring/zcrx.h#L51-L122
[m-selfflush]: https://github.com/torvalds/linux/blob/f69035c81d74357401522b7e4275fa6d7f482a85/io_uring/zcrx.c#L1664-L1691
[m-selftest]: https://github.com/torvalds/linux/blob/f69035c81d74357401522b7e4275fa6d7f482a85/tools/testing/selftests/drivers/net/hw/iou-zcrx.py
[v71-nodev]: https://github.com/torvalds/linux/blob/8cd9520d35a6c38db6567e97dd93b1f11f185dc6/include/uapi/linux/io_uring/zcrx.h#L51-L60
[zcrx-paper]: https://netdevconf.info/0x1A/docs/netdev-0x1a-paper41-talk-paper.pdf
[lwn-zcrx]: https://lwn.net/Articles/1009502/
[gso-paper]: http://vger.kernel.org/lpc_net2018_talks/willemdebruijn-lpc2018-udpgso-paper-DRAFT-1.pdf
[cve-1]: https://nvd.nist.gov/vuln/detail/CVE-2026-43121
[cve-2]: https://nvd.nist.gov/vuln/detail/CVE-2026-43174
[cve-3]: https://nvd.nist.gov/vuln/detail/CVE-2026-45995
[eh-final]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/loop.d#L922
[eh-move]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/loop.d#L960-L961
[eh-slot]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/op.d#L549-L577
[eh-setup]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/uring.d#L858-L861
[eh-origin]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/buffer.d#L31-L38
[eh-recycle]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/buffer.d#L130-L165
