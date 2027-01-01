# Kernel I/O for HTTP

What the operating system offers an HTTP client and server beyond `recv` and `send`: which features change the cost of a request, which only matter at sizes or on hardware HTTP rarely sees, and which `sparkles:event-horizon` still has to grow.

| Field                    | Value                                                                                                                   |
| ------------------------ | ----------------------------------------------------------------------------------------------------------------------- |
| Kernel source read       | Linux v6.18, commit [`7d0a66e4bb90`][linux-tree]                                                                        |
| Floor of the event loop  | Linux 6.1 with a probe for later features ([baseline][async-timeline])                                                  |
| `event-horizon` state    | commit [`64eedfcde24b`][eh-tree]                                                                                        |
| Reused, not repeated     | [`io_uring` features][async-features] · [chronology][async-timeline] · [loop techniques][async-techniques] · [TLS][tls] |
| Other systems, in brief  | `kqueue` (macOS, FreeBSD), completion ports (Windows)                                                                   |
| Measured on this machine | [Local measurements][measurements]                                                                                      |

**Last reviewed:** December 30, 2026

---

## Overview

### What it solves

An HTTP/1.1 exchange over a warm connection is one small write and one small read on each side. The kernel's share of that is most of the cost. Our raw-socket client spends about 97% of its instructions in the kernel ([measurements][measurements]). So the questions that decide performance are few:

1. How many system calls and packets does one exchange take?
2. Does the protocol code ever wait for a timer in the peer's TCP stack?
3. Are bytes copied more often than needed, once bodies are large?
4. Does closing a connection lose data?

The second and fourth are correctness-like: they do not show in a profile, and they cost milliseconds or whole responses. They come first on this page.

### Design philosophy

`io_uring` does not make a small-request server fast by itself. The 2025 study of `io_uring` in database systems states it plainly ([Jasny et al., PVLDB 19][uringdb]):

> _"Simply replacing traditional I/O interfaces with io_uring does not necessarily yield substantial performance benefits."_

The same study finds that [_"Without zero-copy, epoll is only marginally slower than io_uring despite issuing more system calls"_][uringdb], in a workload of 1 MiB transfers. The HTTP evidence [below](#epoll-against-io-uring-for-small-requests) agrees. `event-horizon` uses `io_uring` for its completion model and structured cancellation. The features on this page are second-order gains on top.

---

## Writing a message: one packet, no timer

### Nagle's algorithm meets the delayed acknowledgement

`TCP_NODELAY` is off on a new Linux socket. The send rule is [`tcp_nagle_check`][nagle]:

```c
return partial &&
    ((nonagle & TCP_NAGLE_CORK) ||
     (!nonagle && tp->packets_out && tcp_minshall_check(tp)));
```

A segment smaller than the maximum segment size waits while an earlier small segment is unacknowledged. The receiver, meanwhile, may hold back its acknowledgement: the minimum delay is `HZ/25`, 40 ms, and the maximum `HZ/5`, 200 ms ([`tcp.h#L151-L156`][delack]).

A server that writes the head in one `send` and the body in the next therefore waits for the client's delayed-acknowledgement timer. The first segment goes out at once, the second waits. The client has nothing to send until it has the whole response, so no data packet carries the acknowledgement early.

**`sparkles:http` does exactly this today.** [`writeResponse`][server-write] issues one owned send for the head and another for the body, and [`RingNet.listen`][eh-listen] sets only `SO_REUSEADDR`. We measured a median latency of 41 ms and about 24 requests per second per connection on loopback; setting `TCP_NODELAY` alone removes it ([measurements][measurements-nagle]).

The established implementations all turn the option on by default:

| Implementation | Default                                                                  |
| -------------- | ------------------------------------------------------------------------ |
| nginx          | `tcp_nodelay` merges to 1 ([`ngx_http_core_module.c#L3977`][ng-nodelay]) |
| h2o            | Set on every accepted socket ([`evloop.c.h#L737-L739`][h2o-nodelay])     |
| Go `net`       | Set in [`newTCPConn`][go-nodelay], so every client and server gets it    |
| libcurl        | `set->tcp_nodelay = TRUE` ([`url.c#L435`][curl-nodelay])                 |
| Kestrel        | `NoDelay` is true ([`SocketTransportOptions.cs#L49`][kestrel-nodelay])   |
| undici         | `.setNoDelay(true)` ([`connect.js#L149`][undici-nodelay])                |
| hyper-util     | **Off**: `nodelay: false` ([`http.rs#L241`][hyper-nodelay])              |

hyper-util is the exception. hyper itself usually writes head and body together, which hides the default until a body arrives in pieces.

h2o's comment is worth copying into our listener code: [_"even on linux, the accepted socket might not inherit TCP_NODELAY from the listening socket"_][h2o-nodelay]. Set the option on each accepted socket, not only on the listener.

### Gather the head and the body

`TCP_NODELAY` removes the stall but leaves two system calls and two packets. The fix is one write with two pieces of memory. Three forms exist on `io_uring`:

| Form                                           | Since | Property                                                                                        |
| ---------------------------------------------- | ----- | ----------------------------------------------------------------------------------------------- |
| `IORING_OP_WRITEV` on the socket               | 5.1   | No flags. A write to a peer that closed raises `SIGPIPE`                                        |
| `IORING_OP_SENDMSG` with an `iovec` array      | 5.3   | The `msghdr` must live until submission; flags available; `MSG_NOSIGNAL` always added           |
| `IORING_OP_SEND` with `IORING_SEND_VECTORIZED` | 6.17  | Takes the `iovec` array directly ([`net.c#L385`][vec-use], [commit `6f02527729bd`][vec-commit]) |

The vectored `SEND` was contributed from the Netty side, for the reason we would have: ["While this works it's suboptimal as it also means you need to allocate a struct msghdr that needs to be kept alive until a submission happens."][vec-commit]

`event-horizon` already lowers datagram sends to `SENDMSG` with the `msghdr` and `iovec` kept [in the slot's operand store][eh-op-sendto]. A gathering stream send can use the same storage with a second `iovec`, and works from the 6.1 floor.

Two kernel details simplify the verb:

- **`MSG_NOSIGNAL` needs no caller.** `io_uring` ORs it into every send ([`net.c#L426`][nosignal]). The `kqueue` backend has to pass the flag itself. macOS accepts it, so `SO_NOSIGPIPE` is an alternative and not a need.
- **`MSG_WAITALL` on a stream send makes the kernel finish a short write.** `io_net_retry` continues the transfer until everything is queued ([`net.c#L154-L159`][net-retry]). `sendAll` then needs no loop, and linked operations after it are safe: a send shorter than its minimum calls [`req_set_fail`][send-short], which breaks the chain, and without `MSG_WAITALL` a partial send counts as success.

### Corking and `MSG_MORE`

`MSG_MORE` on a send says that more follows; `TCP_CORK` holds partial segments for the whole socket until it is cleared, with [a 200 ms ceiling][tcp7]. Both serve the case a gathered write cannot: a header written now, a body from another system call (`sendfile`) next. nginx uses the cork for that. With gathered writes available and no `sendfile` ([below](#splice-and-sendfile)), an HTTP library on `io_uring` rarely needs either. `MSG_MORE` stays useful when a streamed body's next chunk is already known to be ready.

`tcp_autocorking` is a third mechanism and is on by default. It coalesces small writes [only while a prior packet waits in a queue below TCP][autocork]. It lowers packet counts under load and does not replace gathering.

---

## Receiving: multishot and shared buffers

A kept-alive connection spends most of its life with a receive outstanding and nothing arriving. A plain owned-buffer `recv` pins a buffer for that whole time. This is the strongest argument for provided buffers in HTTP: **memory per idle connection**, more than speed.

| Feature                             | Since | Behaviour in v6.18                                                                                                        |
| ----------------------------------- | ----- | ------------------------------------------------------------------------------------------------------------------------- |
| Provided buffer ring                | 5.19  | The kernel picks a buffer when data arrives, not when the receive is armed                                                |
| Multishot receive                   | 6.0   | One submission, a completion per arrival. Requires a buffer ring and rejects `MSG_WAITALL` ([`net.c#L799-L804`][recv-ms]) |
| Fairness limit                      | 6.8   | At most [32 receives][ms-retry] in a row before the socket goes to the back of the queue                                  |
| Total limit for a multishot receive | 6.17  | [`sqe->optlen`][recv-ms-lim] ends the multishot after that many bytes                                                     |
| Receive bundle                      | 6.10  | One completion covers several buffers ([commit `2f9c9515bdfd`][recv-bundle]); rejected for `RECVMSG`                      |
| Incremental consumption             | 6.12  | A large buffer is consumed in parts ([commit `ae98dbf43d75`][pbuf-inc]); `CQE_F_BUF_MORE` marks the parts                 |
| More-data hint                      | 5.19  | [`IORING_CQE_F_SOCK_NONEMPTY`][sock-nonempty] says whether to read again at once                                          |

What the measurements in print say about the choice ([Jasny et al.][uringdb], 400 Gbit/s network, Linux 6.17):

- Multishot is most efficient for small messages.
- At about 13 KiB and above, _"even the normal single-shot receive path outperforms multishot due to reduced per-message overheads"_.
- Provided buffer rings _"perform worse than user-supplied buffers and are only useful in multishot scenarios"_.

For HTTP that gives a clear split: a buffer ring for the **head** phase and for idle connections, a direct receive into the caller's buffer for the rest of a **large body**. Measured later, the ring is best used with **one receive at a time**: under multishot a peer that sends single octets pins a whole buffer for each of them ([zero copy](./zero-copy.md#receiving-into-a-buffer-the-kernel-picks)). The byte limit added with `sqe->optlen` would serve that hand-over, but needs 6.17.

A client gains less than a server from multishot. It knows when a response is due, and it needs a receive outstanding on idle pooled connections only to notice that the server closed them. A receive on a buffer ring does that without holding a buffer.

Backpressure is the unsolved part. A multishot receive keeps consuming buffers while the application is slow. [`event-horizon` O16][eh-o16] leans to a bounded queue that cancels and re-arms. An HTTP body reader is the case that will exercise it.

### Polling first

After a client has sent a request, its receive cannot succeed immediately. `IORING_RECVSEND_POLL_FIRST` [skips the first attempt][poll-first] and arms the poll directly; the study reports [up to a 1.5× reduction in cycles][uringdb] for request-response traffic. It is one flag bit, available since 5.19, and it fits every client receive that follows a send and every server receive that follows a response.

---

## Accepting and connecting

**Multishot accept** (5.19) posts one completion per connection. `event-horizon` has it as [`OpAcceptMultishot`][eh-op-accept]. It returns only a descriptor; the peer address costs a `getpeername` ([O17][eh-o17]), which an access log or a rate limiter pays on every connection.

**Accept options.** `accept4` flags such as `SOCK_CLOEXEC` are honoured by the ring's accept ([`net.c#L1618`][accept-prep]). Accepting into a registered slot is possible, but [rejects `SOCK_CLOEXEC`][accept-prep] and, for multishot, requires kernel-chosen slots.

**`SO_REUSEPORT`** gives each loop its own listening queue, and the kernel hashes connections over them. It fits one ring per thread and is what our nginx configuration used. The cost is that a connection stays with the thread it hashed to, and that closing one listener drops what is waiting in its queue unless [`tcp_migrate_req`][sysctl-migrate] is on. That matters for restarts and belongs to [graceful shutdown][graceful].

**`TCP_DEFER_ACCEPT`** delays the accept until data arrives. A completion loop already pays nothing for a silent connection except its descriptor, and the option hides connections from the header timeout. We see no reason to use it.

**`TCP_FASTOPEN`** saves a round trip on a new connection. The client side is [on by default and the server side off][sysctl-tfo]. The kernel must also assume that a middlebox may black-hole it. TLS 1.3 early data competes for the same round trip. A retried SYN can deliver the request twice, so it is limited to [safe and idempotent methods][safe-methods] or to a TLS ClientHello. Not worth a first version.

---

## Zero copy

### Sending

`SEND_ZC` (6.0) and `SENDMSG_ZC` (6.1) pin user pages and post a second completion when the network is done with them. Two independent sources give thresholds:

| Source                                           | Zero copy pays from                  | Conditions                                         |
| ------------------------------------------------ | ------------------------------------ | -------------------------------------------------- |
| [Kernel documentation of `MSG_ZEROCOPY`][zc-doc] | _"writes over around 10 KB"_         | Page pinning, notification through the error queue |
| [Jasny et al.][uringdb]                          | about 1 KiB, with registered buffers | 400 Gbit/s card, one connection, cycles per byte   |

The two do not contradict each other: registered buffers remove the pinning that the first number includes. Between them lies the common response size, so the threshold must be measured on the target, not copied.

Three cases where it does nothing or fails:

- **Loopback.** Packets that reach a local socket [_"will incur a deferred copy"_][zc-loop]. A local benchmark of zero copy shows a loss, always. Our 1 MiB numbers say nothing about it.
- **Kernel TLS.** Installing it clears the socket's mark that zero copy is supported, so the send returns `EOPNOTSUPP` before any TLS code runs, with encryption on the network card too ([zero copy](./zero-copy.md#sending-without-a-copy)). [`tls_sw_sendmsg`][tls-sw] would refuse the flag as well, and encryption in software copies the data anyway.
- **User-space TLS.** The engine writes ciphertext to a fresh buffer. Zero copy of that buffer saves one of the copies that remain, at record sizes of at most 16 KiB.

The buffer must stay untouched until the second completion. `event-horizon` moves buffer ownership into the operation, so its model already fits; the missing part is a slot that completes twice ([O6][eh-o6]).

### Receiving

`RECV_ZC` (6.15) needs a network card with [header/data split, flow steering and receive-side scaling][zcrx], and an administrator who dedicates hardware queues. No library can rely on it. It can be an option for large cleartext bodies on a machine prepared for it; with TLS in user space it saves nothing. [Zero copy](./zero-copy.md#zero-copy-receive) has the requirements and an interface that leaves room for it.

### Splice and `sendfile`

`io_uring` has no `sendfile`. The equivalent is two `SPLICE` operations through a pipe, and [`__io_splice_prep`][splice-async] marks every splice `REQ_F_FORCE_ASYNC`: the kernel hands it to [a worker thread][force-async] instead of running it inline. A static file therefore costs two worker hand-offs per pipe-full. For small and medium files, reading into a registered buffer and sending it with the head in one gathered write is simpler and avoids the threads. For large files, a blocking `sendfile` on the blocking pool is the honest equivalent.

Over TLS the question disappears unless the kernel encrypts: nginx, too, uses `sendfile` on a TLS connection [only when the library reports kernel transmit offload][nginx].

---

## Closing without losing the response

The kernel rule is short. [`__tcp_close`][tcp-close] looks at the receive queue. If any byte is unread, it sends a reset instead of a `FIN`:

> _"Unread data was tossed, zap the connection."_

The reset can overtake the response in the client: its stack discards received data the application has not read yet. RFC 9112 describes [the same failure and its cure][rfc-teardown]:

> _"To avoid the TCP reset problem, servers typically close a connection in stages. First, the server performs a half-close by closing only the write side of the read/write connection. The server then continues to read from the connection until it receives a corresponding close by the client …"_

It happens whenever a server answers before reading the whole request: `413 Content Too Large`, `401` on an upload, a `400` for a malformed head with more bytes behind it, a pipelined request after `Connection: close`. nginx implements the staged close with [limits of 30 s in total and 5 s between reads][ng-linger].

For our server this means a `closeGracefully` path: send `FIN`, read and discard with a byte and time limit, then close. The peer's `FIN` seen by a client works in reverse: a client may half-close after its request, and [this _"does not delimit a request message"_][rfc-teardown] nor cancel interest in the response, so the server must not treat a zero-length read as an abort while it is still producing the response.

**Use the plain `shutdown(2)` system call for the half-close.** `IORING_OP_SHUTDOWN` exists since 5.11, but [`io_shutdown_prep`][shutdown-async] also sets `REQ_F_FORCE_ASYNC`, so every call goes through a kernel worker thread. The system call on a socket does not block.

---

## Dead peers, buffering and other options

| Option                                       | Linux default                                              | What an HTTP library should do                                                                                                                                                                       |
| -------------------------------------------- | ---------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `SO_KEEPALIVE`, `TCP_KEEPIDLE`/`INTVL`/`CNT` | Off; then [2 h, 75 s, 9 probes][keepalive-def]             | Enable on pooled client connections with short values, below common NAT timeouts. For HTTP/2 prefer `PING`, which also tests the peer's application                                                  |
| [`TCP_USER_TIMEOUT`][tcp7]                   | 0: the system's retransmission limit, _"up to 20 minutes"_ | Set on client connections. It is the only bound on a request written to a dead peer that does not need a timer of ours. It also overrides the keepalive limit                                        |
| `TCP_NOTSENT_LOWAT`                          | [Effectively unlimited][lowat]                             | Set for HTTP/2 servers: data queued in the kernel can no longer be reordered by [priority][priority]. It acts through write readiness, so a completion send needs a poll before it, or a byte budget |
| `TCP_QUICKACK`                               | Kernel heuristic                                           | Do not use. [_"This flag is not permanent"_][tcp7], so it must be set again after every receive; it treats the wrong side of the Nagle problem                                                       |
| `TCP_DEFER_ACCEPT`, `TCP_FASTOPEN`           | Off, client only                                           | Do not use at first; see above                                                                                                                                                                       |

Options can also be set from the ring with `SOCKET_URING_OP_SETSOCKOPT` ([since 6.7][cmdsock]). Since `TCP_NODELAY` is set once per connection, one direct `setsockopt` is enough for a first version.

---

## Reducing the fixed cost of an operation

**Registered files** avoid the reference count on the descriptor per operation. The study finds _"only marginal improvements"_ and _"no observable drawbacks"_ ([Jasny et al.][uringdb]). Direct descriptors add a second kind of handle to every API. The value for HTTP is low.

**`DEFER_TASKRUN` with a single issuer** is the configuration the same study recommends, and `event-horizon`'s [exclusive mode][eh-setup] uses it.

**NAPI busy polling** ([6.9][async-timeline]) gave [the best latency in the study][uringdb] when combined with deferred task work. It burns a core while idle and does nothing on loopback. It suits a configuration option, not a default.

**Kernel TLS** is analysed in [TLS § Kernel TLS and io_uring][tls-ktls]. In short: receives need control messages, unprivileged processes cannot load the module, and the gain is confined to `sendfile` and network cards that encrypt.

**Linked operations** can submit "send the request, then receive" as one chain. It saves a submission only when the send does not complete inline, which on a warm connection it does. A plain batch of an independent send and a poll-first receive has the same effect without tying their failure together. We would use links only for timeouts, as [`event-horizon` does][eh-link].

---

## `epoll` against `io_uring` for small requests

[HttpArena][arena] contains servers that differ mainly in the kernel interface. It is the closest thing to a controlled comparison for HTTP we found. Loopback, Linux 6.17, results files at commit `abf96858a917`:

| Pair (`epoll` → `io_uring`)                                          | Peak requests/s ([4096 connections][arena-results]) | CPU per request at a fixed 1 M requests/s |
| -------------------------------------------------------------------- | --------------------------------------------------- | ----------------------------------------- |
| [`vanilla-epoll`][ar-vanilla-e] → [`vanilla-io_uring`][ar-vanilla-u] | 3.95 M → 4.34 M (+10%)                              | 19.5 → 19.2 µs                            |
| [`blood`][ar-blood] → [`blood-http`][ar-blood-http]                  | 4.15 M → 4.29 M (+3%)                               | 18.5 → 18.2 µs                            |
| [`tokio`][ar-tokio] → [`tokio-uring`][ar-tokio-uring]                | 4.19 M → 3.57 M (−15%)                              | 18.8 → 25.3 µs                            |

Only the first pair is clean: the `io_uring` entry runs ["the vanilla-epoll entry's async handler verbatim"][ar-vanilla-meta]. The second compares two authors' servers in one language, the third two minimal servers on different runtimes. **Where the code is the same, CPU per request at a fixed load differs by 1.4%**, which a method that keeps the best of three runs cannot resolve. The larger number in circulation, Netty's [267,371 against 80,820 echo messages per second][netty-uring], compares `io_uring` with the portable Java NIO transport (`NioEventLoopGroup`) on loopback, not with Netty's own `epoll` transport.

Our raw clients say the same from the other side. With 64 connections the `event-horizon` fiber client makes 0.05 system calls per request and the hand-written `epoll` client 2.0, yet kernel instructions differ by only 16%, in favour of the ring at 13 bytes and of `epoll` at 1 KiB. With one connection the ring client costs more: 8.0 against 6.4 µs ([measurements][measurements-clients]).

---

## Other systems

**`kqueue`.** The kernel interface is readiness, and `event-horizon` performs the `recv`/`send` itself after the event ([`kqueue.d`][eh-kqueue]). A gathering send maps to `sendmsg`. Registrations are batched into the wait call since [O27][eh-o27]. macOS and FreeBSD `sendfile` accept [a header array with the file][ng-darwin], which Linux does not, though nginx documents the early bugs of that interface in its source.

**Completion ports.** `WSASend` takes [an array of buffers][wsasend], so gathering is native. An overlapped one neither holds the sender back nor counts exactly: on `windows-latest` of GitHub (default send buffer 128 KiB, peer not reading) a single call of 32 MiB was accepted whole, and a waiting send of 16 KiB to 1 MiB that was cancelled reported zero bytes although the peer received all of them. A non-blocking `send` in pieces of 64 KiB stopped after 128 KiB with an exact count. `TransmitFile` sends [buffers before and after the file][transmitfile], but client editions of Windows [run at most two at a time][transmitfile]. Nothing corresponds to provided buffers in the classic API; the known technique against pinned memory on idle connections is a zero-byte receive, which we did not test.

The portable contract is therefore: gather send, half-close, a per-connection option setter, and "receive into a buffer chosen at arrival" as a capability a backend may lack.

---

## What `event-horizon` has and lacks

| Capability                                              | Today                                                   | Lowest layer already present in `event-horizon-sys` |
| ------------------------------------------------------- | ------------------------------------------------------- | --------------------------------------------------- |
| Owned-buffer `recv`, `send`                             | Yes, [no flags][eh-prep-send]                           |                                                     |
| Gathering send on a stream                              | **No**                                                  | `prepSendMsg`                                       |
| Flags on send (`MSG_MORE`, `MSG_WAITALL`)               | **No**                                                  | Yes                                                 |
| Socket options (`TCP_NODELAY`, keepalive, user timeout) | **No**, only the descriptor escape hatch                | `prepCmdSock`                                       |
| Half-close                                              | **No**                                                  | `prepShutdown`                                      |
| IPv6 listen and connect                                 | **No**: [`socket(AF_INET, …)`][eh-listen]               |                                                     |
| `SO_REUSEPORT`, backlog                                 | No; backlog defaults to [128][eh-listen]                |                                                     |
| Provided buffer ring                                    | Yes, single shot ([`OpRecvSelect`][eh-op-select])       |                                                     |
| Multishot receive on sockets                            | **No**; [multishot read][eh-op-msread] exists for pipes | `prepRecvMultishot`                                 |
| Bundles, incremental buffers, poll-first                | No                                                      | `prepSendBundle`, flags                             |
| Zero-copy send                                          | No ([O6][eh-o6])                                        | `prepSendZc`, `prepSendmsgZc`                       |
| Receive with control data (kernel TLS)                  | No                                                      | `prepRecvMsg`                                       |
| Registered files, NAPI                                  | No                                                      | `registerFiles`, `registerNapi`                     |

The binding layer has nearly everything. The work is in the operation set, the slot state machine for operations that complete twice, and the verbs.

---

## Ranked features

Ranked by effect on HTTP for the work required. "Evidence" states what the rank rests on.

| Rank | Feature                                             | Client benefit                                                           | Server benefit                                   | Evidence                                                          | `event-horizon` work                                           |
| ---- | --------------------------------------------------- | ------------------------------------------------------------------------ | ------------------------------------------------ | ----------------------------------------------------------------- | -------------------------------------------------------------- |
| 1    | `TCP_NODELAY` on every connection                   | High: requests with bodies                                               | **Critical**: removes a 40 ms stall per response | [Measured][measurements-nagle]; six of seven peers default to it  | An option setter on `Stream`; default on in `connect`/`accept` |
| 2    | Gathering stream send, `MSG_WAITALL`                | Head and body in one packet and call                                     | Same; no 512-byte chunk copies                   | Kernel source; every fast server does it                          | `OpSendMsg` with two or more owned pieces                      |
| 3    | Half-close and bounded lingering close              | Low                                                                      | High: early error responses survive              | RFC 9112 §9.6, [`__tcp_close`][tcp-close], nginx                  | `shutdown` as a direct system call; a drain helper             |
| 4    | IPv6 and address-family-neutral sockets             | **Required** for [Happy Eyeballs][eyeballs]                              | Required                                         | Source of `live.d`                                                | Family from `SockAddr`; ring or direct `socket`                |
| 5    | `TCP_USER_TIMEOUT` and keepalive                    | High: bounds requests on dead pooled connections                         | Medium                                           | Kernel defaults of 20 min and 2 h                                 | Same setter as rank 1                                          |
| 6    | Receive with a buffer ring, one at a time           | Medium: cheap close detection on idle connections                        | High: no buffer per idle connection              | Kernel source; study favours it for small messages                | Ring receive op; backpressure rule (O16)                       |
| 7    | `POLL_FIRST` on receives after a send               | Up to 1.5× fewer cycles in the receive path (their hardware)             | Same                                             | Study only; not measured here                                     | One flag on `OpRecv`                                           |
| 8    | `SO_REUSEPORT` listeners                            | None                                                                     | Medium: one ring per thread without hand-over    | nginx practice                                                    | Listener options                                               |
| 9    | `TCP_NOTSENT_LOWAT`                                 | None                                                                     | Medium for HTTP/2 priorities                     | Kernel documentation; no HTTP numbers found                       | Setter, plus poll-writable before a send                       |
| 10   | Receive bundles and incremental buffers             | Low                                                                      | Medium for uploads                               | Commits only; no HTTP numbers found                               | Capability probe; range of leased buffers                      |
| 11   | `SENDMSG_ZC`                                        | Large uploads only                                                       | Large plain-text bodies only                     | Thresholds of 1–10 KiB; useless on loopback and with software TLS | Slots with two completions (O6)                                |
| 12   | NAPI busy polling, registered files                 | Latency-critical deployments                                             | Same                                             | Study: best latency; registered files marginal                    | Loop options                                                   |
| 13   | Kernel TLS                                          | None                                                                     | Static files over HTTP/1.1                       | [TLS page][tls-ktls]                                              | Control-message receive                                        |
| 14   | `RECV_ZC`, `SPLICE`, `TCP_FASTOPEN`, `TCP_QUICKACK` | None for a general library; `RECV_ZC` for prepared hosts, cleartext only | None                                             | Hardware needs; worker threads; not permanent                     | None                                                           |

Ranks 1 to 5 need no kernel newer than the floor and no new completion shape. They are the prerequisites of the HTTP client.

---

## Not verified

- The poll-first, registered-buffer and NAPI gains are quoted from one study on one kind of network card. We could not reproduce them on loopback.
- No published number isolates multishot receive or provided buffers for an HTTP server.
- The zero-byte receive on Windows was not tested.
- The `io_uring` facts were read in v6.18. Kernel 7.2 and later change parts of the zero-copy and bundle code; see the [chronology][async-timeline].

---

## Sources

- Linux v6.18: `io_uring/net.c`, `io_uring/splice.c`, `io_uring/io_uring.c`, `net/ipv4/tcp.c`, `net/ipv4/tcp_output.c`, `net/tls/tls_sw.c`, `include/net/tcp.h`, `Documentation/networking/`
- Jasny et al., _High-Performance DBMSs with io_uring: When and How to use it_, [arXiv 2512.04859v2][uringdb]
- RFC 9112, [section 9.6][rfc-teardown]; [`tcp(7)`][tcp7]
- HttpArena results at commit `abf96858a917`

<!-- References -->

[linux-tree]: https://github.com/torvalds/linux/tree/7d0a66e4bb9081d75c82ec4957c50034cb0ea449
[nagle]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/tcp_output.c#L2140-L2154
[delack]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/net/tcp.h#L151-L156
[keepalive-def]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/net/tcp.h#L179-L181
[autocork]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/ip-sysctl.rst#L371-L378
[lowat]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/ip-sysctl.rst#L1201-L1219
[sysctl-tfo]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/ip-sysctl.rst#L977-L1017
[sysctl-migrate]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/ip-sysctl.rst#L947-L961
[vec-use]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L385
[vec-commit]: https://github.com/torvalds/linux/commit/6f02527729bd31ca4e473bff19fda4ccd5889148
[nosignal]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L426
[net-retry]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L154-L159
[send-short]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L665-L689
[recv-ms]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L799-L804
[recv-ms-lim]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L805-L809
[ms-retry]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L104-L109
[poll-first]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L1176-L1178
[sock-nonempty]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/include/uapi/linux/io_uring.h#L489-L489
[recv-bundle]: https://github.com/torvalds/linux/commit/2f9c9515bdfde9e4df1f35782284074d3625ff8a
[pbuf-inc]: https://github.com/torvalds/linux/commit/ae98dbf43d755b4e111fcd086e53939bef3e9a1a
[accept-prep]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L1610-L1642
[shutdown-async]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L124-L135
[splice-async]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/splice.c#L28-L42
[force-async]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/io_uring.c#L1458-L1469
[zc-doc]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/msg_zerocopy.rst#L22-L25
[zc-loop]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/msg_zerocopy.rst#L238-L246
[zcrx]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/iou-zcrx.rst#L18-L43
[tls-sw]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/tls/tls_sw.c#L1267-L1275
[tcp-close]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/tcp.c#L3140-L3172
[tcp7]: https://man7.org/linux/man-pages/man7/tcp.7.html
[cmdsock]: https://man7.org/linux/man-pages/man3/io_uring_prep_cmd_sock.3.html
[uringdb]: https://arxiv.org/abs/2512.04859v2
[rfc-teardown]: https://www.rfc-editor.org/rfc/rfc9112#section-9.6
[netty-uring]: https://netty.io/news/2020/11/16/io_uring-0-0-1-Final.html
[wsasend]: https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsasend
[transmitfile]: https://learn.microsoft.com/en-us/windows/win32/api/mswsock/nf-mswsock-transmitfile
[ng-nodelay]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3977
[ng-linger]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L3998-L4003
[ng-darwin]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/os/unix/ngx_darwin_sendfile_chain.c#L13-L28
[h2o-nodelay]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/socket/evloop.c.h#L737-L739
[go-nodelay]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/tcpsock.go#L289-L290
[curl-nodelay]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/url.c#L435
[kestrel-nodelay]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Transport.Sockets/src/SocketTransportOptions.cs#L49
[undici-nodelay]: https://github.com/nodejs/undici/blob/24e27aeef35993cb2dfd2fc4bdf76d0c732f659c/lib/core/connect.js#L149
[hyper-nodelay]: https://github.com/hyperium/hyper-util/blob/e391fbb96e43dd74d5706c1449c12def9daa4dee/src/client/legacy/connect/http.rs#L241
[arena]: https://github.com/MDA2AV/HttpArena/tree/abf96858a9175b92688c9521466f0ed1e55b30cd
[arena-results]: https://github.com/MDA2AV/HttpArena/tree/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results
[ar-vanilla-e]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/vanilla-epoll.json
[ar-vanilla-u]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/vanilla-io_uring.json
[ar-vanilla-meta]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/frameworks/vanilla-io_uring/meta.json
[ar-blood]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/blood.json
[ar-blood-http]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/blood-http.json
[ar-tokio]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/tokio.json
[ar-tokio-uring]: https://github.com/MDA2AV/HttpArena/blob/abf96858a9175b92688c9521466f0ed1e55b30cd/site/data/results/tokio-uring.json
[eh-tree]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon
[eh-listen]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live.d#L330-L371
[eh-op-sendto]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/op.d#L134-L142
[eh-op-select]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/op.d#L153-L162
[eh-op-msread]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/op.d#L164-L179
[eh-op-accept]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/op.d#L189-L195
[eh-prep-send]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/uring.d#L254
[eh-link]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/uring.d#L553
[eh-setup]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/uring.d#L857-L861
[eh-kqueue]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d#L1-L30
[server-write]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/server.d#L127-L169
[eh-o6]: ../../specs/event-horizon/open-issues.md
[eh-o16]: ../../specs/event-horizon/open-issues.md
[eh-o17]: ../../specs/event-horizon/open-issues.md
[eh-o27]: ../../specs/event-horizon/open-issues.md
[async-features]: ../async-io/io-uring/features.md
[async-timeline]: ../async-io/io-uring/timeline.md
[async-techniques]: ../async-io/techniques.md
[measurements]: ./measurements/index.md
[measurements-nagle]: ./measurements/index.md#two-writes-without-tcp-nodelay
[measurements-clients]: ./measurements/index.md#system-calls-and-instructions
[tls]: ./tls.md
[tls-ktls]: ./tls.md#kernel-tls-and-io-uring
[nginx]: ./nginx.md
[graceful]: ./concepts.md#graceful-shutdown
[safe-methods]: ./concepts.md#safe-and-idempotent-methods
[priority]: ./concepts.md#stream-priority
[eyeballs]: ./concepts.md#happy-eyeballs
