# TLS for a completion-based client and server

Which TLS library a D, `@nogc nothrow`, io_uring-driven HTTP stack should bind, through which interface, and what the interface gets wrong unless the caller knows better.

| Field           | Value                                                                                                                                                                                                                    |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Question        | Library, interface shape, defaults and verification policy for TLS in `sparkles:http`                                                                                                                                    |
| Libraries read  | OpenSSL [3.5.9][o35] and [4.2-dev][o42], [BoringSSL][boring], [AWS-LC][awslc], [s2n-tls][s2n], [rustls][rustls] and [rustls-ffi][rustlsffi], [mbedTLS][mbed] 4.3.0, [BearSSL][bear]; SChannel and Apple by documentation |
| Libraries run   | OpenSSL 3.5.9 and 4.1.0, AWS-LC 5.12.0                                                                                                                                                                                   |
| Experiments     | [`memory-handshake.d`][x-mem], [`misuse.d`][x-misuse], [`ring-echo.d`][x-ring], [`verify-hostname.d`][x-verify], [`paused-verdict.d`][x-pause], [`thread-scaling.d`][x-threads], [`ktls-probe.d`][x-ktls]                |
| Normative text  | [RFC 9846][rfc9846] (TLS 1.3, July 2026, obsoletes RFC 8446), [RFC 9112 §9.8][rfc9112-98], [RFC 9525][rfc9525] (service identity), [RFC 9849][rfc9849] (ECH), [RFC 10024][rfc10024] (hybrid key agreement)               |
| Companion pages | [Sans-I/O cores](./sans-io.md), [ALPN](./concepts.md#alpn), [kernel I/O](./kernel-io.md), [name resolution](./name-resolution.md), [client policy](./client-policy.md), [security](./security.md)                        |

**Last reviewed:** December 30, 2026

---

## Overview

### The answer in short

1. **Bind the OpenSSL API, not one library.** The same D program runs on OpenSSL 3.5, OpenSSL 4.1 and AWS-LC with four small `#ifdef` bridges. Default to nixpkgs' `openssl` (3.5, a long-term release). Offer AWS-LC as a build choice for servers, where it keeps between a quarter and a ninth of the idle memory and needs less than half the handshake time.
2. **Give libssl a custom `BIO` whose storage is the caller's own buffers.** Ciphertext is read from the slice a completed `recv` returned and written into the slice the next `send` owns. No descriptor reaches libssl, and it performs no I/O: 4690 engine calls in [`ring-echo.d`][x-ring] produced no I/O system call.
3. **Make clear, call and classify one indivisible step.** OpenSSL's error queue belongs to the thread. On 3.5, an error left by another fiber turns a healthy idle connection into a fatal failure.
4. **Do not start with kernel TLS.** It works with io_uring, but every non-data record needs a `recvmsg` with a control buffer, rekeying needs Linux 6.14, and the module needs a privilege to load.
5. **Truncation is an HTTP question.** libssl can say "the peer closed cleanly" or "the transport just ended". Only the message framing can say whether that matters.

### What the engine must look like

`sparkles:event-horizon` hands an owned buffer to the kernel and gets it back with a result. A TLS layer that owns the socket cannot fit: it would block, or it would call `read` where the loop wants a submitted operation. What fits is a [sans-I/O](./concepts.md#sans-io) engine with this contract, which [`tls_engine.d`][x-engine] implements in about 400 lines:

```d
enum Step { done, wantInput, wantOutput, closed, truncated, failed }

size_t feed(return scope const(ubyte)[] cipher);  // from recv
void   feedEof();                                 // recv returned 0
void   lendOutput(return scope ubyte[] buffer);   // for the next send
const(ubyte)[] take(return scope ubyte[] scratch);
Step   handshake();
Step   read(ubyte[] plain, out size_t n);
Step   write(in ubyte[] plain, out size_t n);
Step   shutdown();
```

`wantInput` and `wantOutput` are not errors and not readiness. They mean "give me bytes" and "take bytes", and either can come from either direction: a read can need output, and a write can need input.

---

## The interface: three ways to feed libssl

OpenSSL reads and writes through a `BIO`. Three carriers avoid the socket.

| Carrier                              | Queue lives in       | Copies of ciphertext per record, besides encryption | Kept idle (3.5.9, both ends) | Back-pressure                        |
| ------------------------------------ | -------------------- | --------------------------------------------------- | ---------------------------- | ------------------------------------ |
| Two `BIO_s_mem`                      | A growing heap block | 2 (into the BIO, out of the BIO)                    | 171.8 KiB                    | None: the queue grows                |
| `BIO_new_bio_pair`                   | Two fixed rings      | 2                                                   | 196.2 KiB                    | `wantOutput` when the ring is full   |
| Custom `BIO_METHOD` over the buffers | The caller           | 1 (between the caller's buffer and libssl's)        | 123.7 KiB                    | `wantOutput` when the buffer is full |

A further copy happens inside libssl in every case, between its record buffer and the BIO. The custom method removes the queue, not that copy.

The custom BIO is 60 lines: `write`, `read` and `ctrl`. It needs `BIO_CTRL_FLUSH` to return 1, and a retry flag when it has nothing to give. curl uses the same shape to put libssl inside its [connection filters](./curl.md); its method is named ["OpenSSL CF BIO"][curl-bio].

Two modes are required once buffers move between calls:

- `SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER`, because a retried write may come from another address.
- `SSL_MODE_ENABLE_PARTIAL_WRITE`, because otherwise a write is all or nothing.

### Measured: cost of a connection

[`memory-handshake.d`][x-mem] counts every allocation through `CRYPTO_set_mem_functions`. AMD Ryzen 9 7940HX, a shared and busy host, P-256 certificate. Allocation counts are exact; times are one run and vary by a few percent.

| Case (allocations are client + server)  | OpenSSL 3.5.9       | OpenSSL 4.1.0       | AWS-LC 5.12.0     |
| --------------------------------------- | ------------------- | ------------------- | ----------------- |
| New connection objects                  | 35 + 30             | 36 + 30             | 29 + 26           |
| TLS 1.3 full, default group             | 1015 + 711, 556 µs  | 1008 + 705, 549 µs  | 269 + 129, 248 µs |
| TLS 1.3 full, X25519 only               | 954 + 674, 430 µs   | 946 + 672, 425 µs   | 253 + 116, 198 µs |
| TLS 1.3 resumed                         | 587 + 624, 252 µs   | 596 + 623, 239 µs   | 75 + 106, 87 µs   |
| TLS 1.2 full                            | 704 + 407, 354 µs   | 673 + 385, 350 µs   | 228 + 74, 186 µs  |
| TLS 1.2 resumed                         | 225 + 241, 54 µs    | 216 + 224, 52 µs    | 24 + 48, 17 µs    |
| Heap requested in the default handshake | 341 + 236 KiB       | 343 + 236 KiB       | 40 + 37 KiB       |
| Process set-up                          | 16133, 589 KiB kept | 16396, 569 KiB kept | 516, 139 KiB kept |

The time is for both ends on one core.

| Established TLS 1.3, both ends         | OpenSSL 3.5.9 | OpenSSL 4.1.0 | AWS-LC 5.12.0 |
| -------------------------------------- | ------------- | ------------- | ------------- |
| Kept while idle, window carrier        | 123.7 KiB     | 126.4 KiB     | 13.5 KiB      |
| The same, `SSL_MODE_RELEASE_BUFFERS`   | 58.7 KiB      | 61.4 KiB      | 13.5 KiB      |
| Allocations per 16 KiB record, send    | 3 (4)         | 3 (4)         | 0             |
| Allocations per 16 KiB record, receive | 1 (3)         | 1 (3)         | 0             |
| One record, both ends                  | 4.4 µs        | 4.4 µs        | 3.5 µs        |
| Stack used by a handshake              | 11.6 KiB      | 16.2 KiB      | 26.8 KiB      |

Figures in brackets are with released buffers.

What this says to the design:

- **"No allocation on the hot path" cannot be promised with OpenSSL 3.5 or 4.1.** Each sent record allocates three 40-byte bookkeeping nodes, [here][o35-sub1] and [here][o35-sub2]. The 4.2 branch [puts them inline][o42-sub]. The claim to make is "no GC, and libcrypto's allocations go to a hook".
- **Turn on `SSL_MODE_RELEASE_BUFFERS`.** It halves idle memory and the throughput difference is within noise. The buffers it frees are 16,569 bytes for [writing][o35-wbuf] and 16,716 for [reading][o35-rbuf].
- **The allocator hook is global and must be first.** `CRYPTO_set_mem_functions` returns 0 when it fails, ["almost always because allocations have already happened"][o42-memfail]. In one process with libcurl, whoever is first wins. A library must not install it.
- **A handshake uses up to 27 KiB of stack**, against the scheduler's [64 KiB default][eh-stack]. It fits, but an application callback invoked from inside has what is left.

### Measured: a real socket, and no I/O inside libssl

[`ring-echo.d`][x-ring] runs eight clients and a server on one thread, over `recv` and `send` with owned buffers. All eight handshakes interleave, and each connection echoes 1 MiB. The engine calls run with the kernel's syscall user dispatch armed, so a system call from inside libssl traps and is counted.

In 4690 engine calls there were none or one voluntary context switch, depending on the run (a page fault can cause one), and 28 of the calls made a system call: `brk` (the heap) 4 times and `getpid` 24 times. Nothing else was called. This is evidence for this path, not a proof for all of libcrypto: opening a trust store, loading a provider or reading `openssl.cnf` are file I/O. Do those when a context is created, on the blocking pool.

---

## Misuse that the binding must make impossible

Each item is shown by [`misuse.d`][x-misuse] or [`verify-hostname.d`][x-verify] unless a source is given.

### The error queue and fibers

`SSL_get_error` in 3.5 looks at the thread's error queue before it looks at the connection ([source][o35-geterr]):

```c
if (check_err && (l = ERR_peek_error()) != 0) {
    if (ERR_GET_LIB(l) == ERR_LIB_SYS)
        return SSL_ERROR_SYSCALL;
    else
        return SSL_ERROR_SSL;
}
```

A fiber that never migrates still shares the queue with every other fiber on its thread. With another fiber's error left in it, a healthy connection that merely needs input reports `SSL_ERROR_SSL`. The program shows it on 3.5.9.

OpenSSL 4.0 [removed the dependency][o42-geterr]: "it is no longer necessary to empty the error queue before the TLS/SSL I/O operations". The program shows 4.1.0 returning `SSL_ERROR_WANT_READ` in the same state. AWS-LC [still peeks][aws-geterr], and BoringSSL [clears on entry][boring-clear].

Three rules follow:

- `ERR_clear_error`, the call and `SSL_get_error` are one private function. Nothing parks in between.
- An application callback that libssl invokes must not park. It would leave a half-finished call on the stack and let another fiber touch the queue. Certificate checks that need a thread go through [`SSL_set_retry_verify`][o42-retry], which suspends the handshake as a return value.
- Any other libcrypto use in the process (a hash, a key load) may leave an error behind. The binding clears before, not only after.

### Truncation

The same 26 response bytes, followed by three endings:

| The transport delivers                        | OpenSSL reports                   | Engine      |
| --------------------------------------------- | --------------------------------- | ----------- |
| `close_notify`, then FIN                      | `ZERO_RETURN`                     | `closed`    |
| FIN only                                      | `SSL_ERROR_SSL`, "unexpected EOF" | `truncated` |
| FIN only, with `SSL_OP_IGNORE_UNEXPECTED_EOF` | `ZERO_RETURN`                     | `closed`    |

The third row is an attack that succeeded. The option exists because servers omit the alert, and its documentation allows it only ["if the protocol running over TLS can detect a truncation attack itself"][o35-opts], and if the application checks for one.

HTTP can detect it in two of three cases. [RFC 9112 §9.8][rfc9112-98] says a client should treat a response as complete once it has the `Content-Length` bytes or the terminal chunk, and then:

> A response that has neither chunked transfer coding nor Content-Length is complete only if a valid closure alert has been received. Treating an incomplete message as complete could expose implementations to attack.

So never set the option. Report `truncated` as its own value. The HTTP/1.1 layer ignores it after a self-delimited message and fails a [close-delimited](./concepts.md#message-framing) one. HTTP/2 frames everything, so there the difference only matters for diagnostics.

Before 3.0 this ending was `SSL_ERROR_SYSCALL` with `errno` 0. Much sample code still tests for that, and AWS-LC still reports it that way.

### Closing silently disables resumption

`SSL_free` on a connection that never sent `close_notify` [removes its session from the cache][o42-badsess] and marks it not resumable. A client that closes the socket and frees the object therefore never resumes, with no error anywhere. Send the alert, or call `SSL_set_shutdown` once the HTTP exchange is known to be complete. AWS-LC does not do this.

RFC 9112 requires the alert from clients anyway: "Clients MUST send a closure alert before closing the connection."

### Host names

| Trap                                                  | OpenSSL 3.5.9                     | 4.1.0              | AWS-LC              | Rule for the binding                            |
| ----------------------------------------------------- | --------------------------------- | ------------------ | ------------------- | ----------------------------------------------- |
| No name configured: chain is checked, identity is not | accepts                           | accepts            | accepts             | A client engine cannot be built without a name  |
| Empty name                                            | disables the check                | disables the check | disables the check  | Refuse before the library sees it               |
| Name with a leading dot matches any subdomain         | accepts                           | accepts            | accepts             | Refuse                                          |
| Certificate without SAN, matching common name         | accepts                           | rejects            | accepts             | `X509_CHECK_FLAG_NEVER_CHECK_SUBJECT`           |
| Partial wildcard, `f*.example`                        | accepts                           | accepts            | never matches       | `X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS`          |
| IP address given to `SSL_set1_host`                   | [checks the IP SAN][o35-set1host] | not tested         | treats it as a name | Branch on the type yourself                     |
| Trailing dot, `example.test.`                         | rejects                           | refused as invalid | rejects             | Strip one dot before SNI and verification       |
| `[2001:db8::7]` as in a URL                           | rejects                           | refused as invalid | rejects             | Strip the brackets; address goes to the IP call |

[RFC 9525][rfc9525-cn] forbids the common name ("MUST NOT be used to identify a service") and requires that a wildcard be a [complete label][rfc9525-wild]. OpenSSL dropped the common name by default [in 4.1][o42-cn], so 3.5 needs the flag.

An address is never sent in SNI: ["Literal IPv4 and IPv6 addresses are not permitted"][rfc6066-sni].

The names of the calls are in motion. `SSL_set1_host` is [deprecated in 4.0][o42-dnsname] and `X509_check_host` [in 4.1][o42-checkhost]. `X509_VERIFY_PARAM_set1_host` and `X509_VERIFY_PARAM_set1_ip_asc` exist in every version and in AWS-LC, so use those two.

### A read that wants to write

A peer can send `KeyUpdate` with "update requested". [RFC 9846][rfc9846-ku] obliges the receiver to answer before its next data. In the experiment, the read that consumes the message returns `wantInput` with no output pending. The next 10-byte write is 59 bytes on the wire instead of 32, because the answer goes first.

So a client that only reads (a long download) does not answer until it writes. That is allowed. A loop that waits for output after every read would wait forever.

### Others

- **Renegotiation.** Set `SSL_OP_NO_RENEGOTIATION`. TLS 1.3 has none, and HTTP/2 over TLS 1.2 [MUST disable it][rfc9113-921].
- **Post-handshake authentication.** An HTTP/2 client must treat a `CertificateRequest` after the handshake as [a connection error][rfc9113-923]. Do not offer the extension.
- **`SIGPIPE`.** On Linux io_uring adds `MSG_NOSIGNAL` [itself][lnx-nosig], so a send to a closed peer returns `EPIPE`. The kqueue backend calls [`send` with flags 0][eh-kqsend], so on macOS the same event kills a process that has not ignored the signal. macOS accepts `MSG_NOSIGNAL` too, so one flag on each send is enough; `SO_NOSIGPIPE` on the socket [works as well](./platforms.md#options-writes-and-closing).
- **Library contexts.** Freeing an `OSSL_LIB_CTX` while a key created with it is still alive crashed 4.1.0. Keys, certificates and contexts need one owner with a fixed order.
- **Handshake buffer.** Until recent patch releases, OpenSSL allocated the full advertised size of an incoming handshake message, about 128 KiB for a ClientHello, before it had arrived ([changelog][o42-hollow]). A server needs a handshake deadline and a cap on pending handshakes regardless of the version.

---

## The libraries compared

| Library           | Sans-I/O                                                 | Allocation hook                           | kTLS                                      | Default key share is hybrid          | ECH client          | Error state                    | Licence                |
| ----------------- | -------------------------------------------------------- | ----------------------------------------- | ----------------------------------------- | ------------------------------------ | ------------------- | ------------------------------ | ---------------------- |
| OpenSSL 3.5       | Yes, custom BIO                                          | Process-wide, before first use            | Yes                                       | [Yes][o42-shares]                    | No                  | Thread queue                   | Apache-2.0             |
| OpenSSL 4.x       | Same                                                     | Same                                      | Yes                                       | Yes                                  | [Yes, 4.0][o42-ech] | Per connection                 | Apache-2.0             |
| BoringSSL         | Same                                                     | [Weak symbols][boring-alloc] at link time | No; [exposes the secrets][boring-secrets] | [Yes][boring-groups]                 | [Yes][boring-ech]   | Thread queue, cleared on entry | Apache-2.0             |
| AWS-LC            | Same                                                     | [Function][aws-alloc], once               | No; [exposes the secrets][aws-secrets]    | [Yes][aws-groups]                    | [Yes][aws-ech]      | Thread queue                   | Apache-2.0 or ISC      |
| s2n-tls           | [Send and receive callbacks][s2n-cb]                     | [Function][s2n-alloc]                     | Yes; TLS 1.3 is ["unsafe"][s2n-ktls]      | Policy-dependent                     | Not found           | Thread-local                   | Apache-2.0             |
| rustls 0.24-dev   | Yes, [caller owns input and output][rustls-port]         | Rust global allocator                     | [Secrets exported][rustls-secrets]        | Yes with aws-lc-rs                   | Yes                 | Values                         | Apache-2.0, ISC or MIT |
| rustls-ffi 0.15.8 | [Callbacks][rffi-read]; no unbuffered API                | None                                      | Not exposed                               | Yes with aws-lc-rs                   | [Yes][rffi-ech]     | Values                         | Same                   |
| mbedTLS 4.3       | [Send and receive callbacks][mbed-bio]                   | Not checked                               | Not found                                 | Not found                            | Not found           | Values                         | Apache-2.0 or GPL-2.0+ |
| BearSSL           | [State machine with visible buffers][bear-engine]        | Never allocates                           | No                                        | No; [TLS 1.2 at most][bear-ver]      | No                  | Values                         | MIT                    |
| SChannel          | Yes: `SecBuffer` arrays, [decrypts in place][ms-decrypt] | None                                      | No                                        | [No, disabled by default][ms-groups] | Not checked         | Values                         | Windows                |
| Secure Transport  | Callbacks                                                | None                                      | No                                        | No; [TLS 1.2 at most][apple-st]      | No                  | Values                         | [Deprecated][apple-io] |
| Network.framework | No: it owns the connection and its queue                 | None                                      | No                                        | Not checked                          | Not checked         | Values                         | macOS                  |

Notes on the serious candidates:

**OpenSSL.** 3.5 is supported [until April 8, 2030][o-strategy]; 4.0 until May 14, 2027 and 4.1 until November 23, 2027. The next long-term release is due in April 2027. ABI is stable within a major version. No other library here publishes a support date that far out, and the static application build already links this one.

**AWS-LC.** Fork of BoringSSL with [a stable public API, and stable ABI on its long-term branches][aws-versioning]. The measurements above are its case. nixpkgs' package ships an `openssl.pc`, so the ImportC shim builds unchanged. Its [CI covers][aws-readme] Linux, macOS, Windows, iOS and Android. Against it: no kernel TLS, and it exports OpenSSL's symbol names. A program that also links OpenSSL statically has a collision, and hue's static build does exactly that [through libcurl][sp-static].

**BoringSSL.** Its README settles it: ["there are no guarantees of API or ABI stability"][boring-readme].

**rustls.** Its core has the interface this page asks for. 0.24 [removed the separate "unbuffered" API][rustls-port] "because the main API now lets you own the buffers". The C binding is on 0.23.49 and exposes only the buffered path: ciphertext and plaintext each pass through a queue inside the library. A D binding would have to write its own Rust shim, and the build gains a Rust toolchain. It is the strongest memory-safety argument available, so revisit when rustls-ffi reaches 0.24. The FFI layer is not free of such bugs either: `server_name` had [a use after free][rffi-uaf] until 0.15.7.

**s2n-tls.** The callback interface works, but the client side is secondary, Windows needs MinGW with AWS-LC, and it needs another library's libcrypto. It adds a layer over AWS-LC without solving anything AWS-LC leaves open.

**mbedTLS, BearSSL, wolfSSL.** No post-quantum group in the first, no TLS 1.3 in the second. The pinned nixpkgs removed [BearSSL as "unmaintained"][nix-aliases] and [wolfSSL for its "unclear licensing situation"][nix-wolf] (it is GPLv3 or commercial).

**Platform stacks.** SChannel can be driven without I/O, and `sspi.h` is a usable second backend. Apple has no maintained sans-I/O TLS: Secure Transport is deprecated and stops at TLS 1.2, and Network.framework owns the socket. curl [dropped Secure Transport][curl-dep] and now combines OpenSSL for the protocol with Apple's trust evaluation. **One protocol engine everywhere, with the platform used only for trust,** is the shape to copy.

### Speed, from others

rustls' report of [March 7, 2026][rustls-bench], Xeon E-2386G, one thread, all three libraries built by the authors of one of them:

|                                          | BoringSSL `30cd935` | OpenSSL 3.6.1 | rustls 0.23.37 |
| ---------------------------------------- | ------------------- | ------------- | -------------- |
| TLS 1.3 AES-256-GCM send, MB/s           | 7564.71             | 5844.35       | 7421.02        |
| Same, receive                            | 6217.68             | 6237.52       | 7332.91        |
| Full TLS 1.3 ECDSA, server, handshakes/s | 4981.38             | 3176.58       | 6786.26        |
| Resumed TLS 1.3, server, handshakes/s    | 5687.32             | 3780          | 7249.08        |

HAProxy's [comparison of May 6, 2025][ha-stacks] on 64 Graviton4 cores: full handshakes above 63,000/s with AWS-LC 1.32, about 42,500/s with OpenSSL 3.1 to 3.4, about 21,000/s with 3.0. For resumption, 3.0.14 peaked at 3,700/s while a patched AWS-LC reached 183,000/s.

The often repeated "OpenSSL 3 does not scale" is a statement about 3.0. rustls' [threading report][rustls-threads] shows "the improvements made between OpenSSL 3.0 and 3.4", and [`thread-scaling.d`][x-threads] on 3.5.9 found no repeatable difference between one shared `SSL_CTX`, one per thread, and one `OSSL_LIB_CTX` per thread, up to 16 threads. The machine was not idle: single cells moved by a quarter from run to run. HAProxy still measured only 25,000 to 28,000 resumptions/s for 3.1 to 3.4, so a proxy-class server should repeat that test.

---

## Kernel TLS and io_uring

The kernel can take over the record layer of a socket after the handshake. [`ktls-probe.d`][x-ktls] checks each step. The host has no `tls` module loaded, so there it prints `SKIP:`. The results below are from a virtual machine with the same 6.18.26 kernel.

| Step                                              | Result                                                                     |
| ------------------------------------------------- | -------------------------------------------------------------------------- |
| libssl with a custom BIO and `SSL_OP_ENABLE_KTLS` | Offers both keys to the BIO, then writes plaintext to it                   |
| `IORING_OP_SEND` of 18 bytes                      | 40 bytes on the wire: one TLS 1.3 record                                   |
| `IORING_OP_RECV`, two data records waiting        | 12 bytes of plaintext, both records                                        |
| `IORING_OP_RECV`, a `KeyUpdate` is next           | `EIO`                                                                      |
| `recvmsg` with a control buffer                   | Type 22 (handshake), message 24 (`KeyUpdate`)                              |
| The next receive                                  | `EKEYEXPIRED` until a new `TLS_RX` key is installed; then data flows again |
| `IORING_OP_RECV`, `close_notify` is next          | `EIO`; `recvmsg` shows type 21                                             |

The kernel documentation says the same: ["If no cmsg buffer is provided, an error is returned if a control message is received"][lnx-cmsg], and reads after a `KeyUpdate` ["will fail with EKEYEXPIRED"][lnx-rekey].

Consequences:

- A kTLS connection on this loop needs a **`recvmsg` verb that returns control data**. `event-horizon` uses `RECVMSG` for datagrams and discards the control part. A plain `recv` cannot tell a `NewSessionTicket`, which is a handshake record too, from a failure.
- Taking the keys from a custom BIO uses control numbers from OpenSSL's [internal header][o35-ktlsctl]. A public route exists in BoringSSL and AWS-LC, which export the traffic secrets.
- **Rekeying needs Linux 6.14**: `EKEYEXPIRED` is absent from `tls_sw.c` in v6.13 and present in v6.14. The event loop's floor is 6.1. On an older kernel, a peer that sends `KeyUpdate` ends the connection.
- **An unprivileged process cannot load the module.** The kernel requests it only [for `CAP_NET_ADMIN`][lnx-ulp]. Success therefore depends on what else ran on the machine.
- The code is a live attack surface. [CVE-2026-145930][cve-ktls], published December 16, 2026, let a local user write to files that were only readable, through kTLS and `splice`. It was fixed in 6.1.195, 6.6.165, 6.12.122, 6.18.68 and 7.3.9. [CVE-2026-80904][cve-ktls2] let `splice` deliver records that had failed authentication.

What kTLS buys is `sendfile` and zero-copy of file data, and network cards that encrypt. HTTP/1.1 static files gain. HTTP/2 puts a frame header before every piece of a file, so it should gain less; we did not measure it. Neither is needed in a first version, and the engine contract does not change if it comes later: the `onKernelKeys` hook in the experiment is all that was added.

---

## Protocol features

**[ALPN](./concepts.md#alpn).** Offer `h2` and `http/1.1`. On the server, no overlap must be the fatal `no_application_protocol` alert, which the selection callback returns as `SSL_TLSEXT_ERR_ALERT_FATAL`. Returning "no acknowledgement" instead continues without ALPN. The experiment checks all three outcomes. `SSL_CTX_set_alpn_protos` returns 0 for success, the reverse of its neighbours. A pooled client should be able to offer only `http/1.1`, for upgrades and for a peer known to be broken.

**Resumption.** It cut the TLS 1.3 handshake by 41% on OpenSSL 3.5.9 and by 56% on AWS-LC. TLS 1.3 tickets arrive after the handshake as ordinary records, so a client that never reads never has one. RFC 9846 adds that clients ["SHOULD NOT reuse a ticket for multiple connections"][rfc9846-ticket], because reuse lets an observer link them. A client cache is therefore a small stack per origin from which a connection _takes_ a ticket. The key must contain everything that affects verification: host, port, trust configuration, client certificate and ALPN offer. [curl's advisories](./curl.md) show what a missing component costs.

**0-RTT.** Leave it off. TLS ["does not provide inherent replay protections for 0-RTT data"][rfc9846-replay], clients ["MUST NOT send unsafe methods"][rfc8470-4] in it, and a server needs status 425 and shared anti-replay state. Chromium still has it [disabled by default][cr-0rtt] for TCP. If it is ever added, it belongs next to [safe retry](./concepts.md#replay-and-retry), not in the TLS layer.

**Post-quantum key agreement.** X25519MLKEM768 is [RFC 10024][rfc10024] and the default first choice in OpenSSL since 3.5, in BoringSSL and in AWS-LC. OpenSSL [sends two key shares][o42-shares], hybrid and X25519, so a server without the hybrid costs no extra round trip. The price measured here is 1234 bytes more from the client, 1088 more from the server, and about 125 µs of CPU for both ends. The client sends 1639 bytes in all, most of them the ClientHello, which therefore no longer fits one Ethernet-sized TCP segment. A server must be able to assemble it. Do not set a group list: that is how an application loses the next default.

**ECH** is [RFC 9849][rfc9849], March 2026. Its configuration arrives in the DNS [HTTPS record](./name-resolution.md#https-records), so it needs the resolver first, and OpenSSL only has it from 4.0. Leave a place in the client's connect parameters for it.

---

## Verification

### Trust stores

| System     | Source                                                                                                                                                                                                                |
| ---------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Linux      | No standard. Go tries [six files in order][go-roots]: Debian `/etc/ssl/certs/ca-certificates.crt`, Fedora `/etc/pki/tls/certs/ca-bundle.crt`, openSUSE `/etc/ssl/ca-bundle.pem`, two more, Alpine `/etc/ssl/cert.pem` |
| NixOS      | The Debian path. nixpkgs' OpenSSL compiles [that path][nix-certs] in and reads [`NIX_SSL_CERT_FILE`][nix-certenv] before `SSL_CERT_FILE`                                                                              |
| BSD        | [`/etc/ssl/cert.pem` or `/usr/local/etc/ssl/cert.pem`][go-roots-bsd], by system                                                                                                                                       |
| Android    | A [directory][go-roots-android]: `/system/etc/security/cacerts`, plus user certificates                                                                                                                               |
| macOS, iOS | No usable file. [`SecTrustEvaluateWithError`][apple-trust] with the server's chain                                                                                                                                    |
| Windows    | [`CertGetCertificateChain`][go-win] and the SSL chain policy                                                                                                                                                          |

A **static program cannot rely on the path compiled into its OpenSSL**: that is the path of the distribution that built it. Probe the list, honour `SSL_CERT_FILE` and `SSL_CERT_DIR`, and fail with an error that names every path tried. "Unable to get local issuer certificate" is the message users see otherwise.

On macOS and Windows, let OpenSSL run the handshake with its own chain building replaced, then pass the peer's chain and the host to the system. This is [curl's design][curl-apple]. The call can block on the network, so it goes to another thread through `SSL_set_retry_verify`. [`paused-verdict.d`][x-pause] shows that both libraries can wait for it; the results are on the page about [platforms](./platforms.md#keep-it-off-the-loop).

### Revocation

OpenSSL checks nothing unless [`X509_V_FLAG_CRL_CHECK`][o42-crl] is set and the caller supplies the lists. In 2026 there is no simple substitute:

- Let's Encrypt [turned its OCSP service off][le-ocsp] on August 6, 2025. Stapling cannot be required.
- Firefox [checks a local set of all revocations][moz-crlite] since version 137 and planned to stop OCSP for domain-validated certificates in 142. It costs about 300 kB per day.
- Chromium verifies against its own pushed [`CRLSet`][cr-crlset].
- Lifetimes shrink: the CA/Browser Forum [voted for 47 days][cab-47] as the maximum by March 2029.

Both working solutions are distribution channels that a library does not have. The honest position is to do what Go and curl on Linux do, check nothing by default, to say so in the documentation, and to use the system's verdict on macOS and Windows.

### Testing it

`X509_VERIFY_PARAM_set_time` moves the verification clock, and [`verify-hostname.d`][x-verify] uses it to expire a certificate. With `TestClock` supplying that time and a certificate authority made in memory, the whole of verification is testable without files, network or waiting.

---

## Recommendation candidates

| Decision          | Candidate                                                                                            | Rejected alternative, and why                                        |
| ----------------- | ---------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| API               | The OpenSSL API subset common to 3.5, 4.x and AWS-LC, imported by an ImportC shim                    | rustls-ffi: extra queue, no caller-owned buffers, Rust toolchain     |
| Default library   | OpenSSL 3.5 from nixpkgs                                                                             | AWS-LC: collides with the OpenSSL already in the static applications |
| Second library    | AWS-LC, for servers with many connections                                                            | s2n-tls: another layer on the same libcrypto                         |
| Boundary          | A `TlsEngine` struct with the contract above; the loop code is generic over it                       | A blocking `SSL_set_fd` on a thread                                  |
| Carrier           | Custom BIO over the owned buffers                                                                    | Memory BIOs: an unbounded queue and one more copy each way           |
| Address stability | The BIO holds a pointer to the engine, so the engine is heap-allocated or pinned                     | A movable value: the pointer dangles after a move                    |
| Policy            | TLS 1.2 minimum, library defaults for groups and ciphers, no renegotiation, no compression, no 0-RTT | Own cipher lists: they age                                           |
| Trust             | Probe bundles on Linux, system evaluation on macOS and Windows                                       | Shipping Mozilla's list: stale the day after release                 |
| Kernel TLS        | Later, behind the same engine                                                                        | Now: see above                                                       |
| Error text        | The library's reason string is copied into the error value at classification time                    | Reading the queue later: another fiber has cleared it                |

### Open questions

1. Is AWS-LC worth being the default for a statically linked server that has no libcurl? The evidence says yes on cost and no on support horizon.
2. Who owns process-wide initialisation when an application also uses OpenSSL through another library?
3. Should the engine own a plaintext buffer at all? `SSL_read_ex` copies out of the record buffer. SChannel, rustls and BearSSL can lend the plaintext instead. An interface that returns a slice allows both, at the price of a lifetime rule.
4. How large may a record be when latency matters? A receiver cannot deliver any byte of a 16 KiB record before all of it has arrived. See [h2o](./h2o.md) for a server that varies the size.

---

## Not verified

- Windows and macOS were read here from documentation and from curl's and Go's source. Handshakes and certificate verdicts were run later on macOS and under Wine: see [platforms](./platforms.md).
- BoringSSL: read, not measured. The programs did not link against it.
- AWS-LC and OpenSSL 4.1 were measured with the same sources but not for every program: [`ring-echo.d`][x-ring] ran on 3.5.9 only.
- "Not found" in the table means a search of the public headers and the changelog had no hit.

## Sources

- The clones named in the reference list, at the revisions in the links.
- [Integrating C Libraries (ImportC)](../../guidelines/importc-c-libraries.md), whose conventions the shim follows. Two additions: `_FORTIFY_SOURCE` must be undefined before glibc's headers, and an engine's shim package needs `targetType "sourceLibrary"`.

<!-- References -->

[x-mem]: ./tls-experiments/memory-handshake.d
[x-misuse]: ./tls-experiments/misuse.d
[x-ring]: ./tls-experiments/ring-echo.d
[x-verify]: ./tls-experiments/verify-hostname.d
[x-pause]: ./tls-experiments/paused-verdict.d
[x-threads]: ./tls-experiments/thread-scaling.d
[x-ktls]: ./tls-experiments/ktls-probe.d
[x-engine]: ./tls-experiments/support/src/tls_engine.d
[eh-stack]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/sched.d#L134
[eh-kqsend]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d#L821
[sp-static]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/nix/packages/static-apps.nix#L311-L325
[o35]: https://github.com/openssl/openssl/tree/45e844fa2a14ec92d146bd8f5778ac130b6625fb
[o42]: https://github.com/openssl/openssl/tree/94d676faf9d5edf304e43899d835e6a57c4b4384
[o35-sub1]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/crypto/packet.c#L110
[o35-sub2]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/crypto/packet.c#L380
[o35-wbuf]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/record/methods/tls_common.c#L196
[o35-rbuf]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/record/methods/tls_common.c#L261
[o35-geterr]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/ssl_lib.c#L4844-L4853
[o35-opts]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/doc/man3/SSL_CTX_set_options.pod?plain=1#L220-L222
[o35-set1host]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/ssl/ssl_lib.c#L1137-L1153
[o35-ktlsctl]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/include/internal/bio.h#L41-L45
[o42-sub]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/include/internal/packet_inline.h#L30-L75
[o42-memfail]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/doc/man3/OPENSSL_malloc.pod?plain=1#L253-L254
[o42-geterr]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L2284-L2286
[o42-retry]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/doc/man3/SSL_set_retry_verify.pod?plain=1#L15-L26
[o42-badsess]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/ssl/ssl_sess.c#L1351-L1358
[o42-cn]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L666-L675
[o42-dnsname]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L2079-L2085
[o42-checkhost]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L917-L922
[o42-hollow]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L1847-L1855
[o42-shares]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L3474-L3478
[o42-ech]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/CHANGES.md?plain=1#L2017
[o42-crl]: https://github.com/openssl/openssl/blob/94d676faf9d5edf304e43899d835e6a57c4b4384/doc/man3/X509_VERIFY_PARAM_set_flags.pod?plain=1#L192-L196
[o-strategy]: https://openssl-library.org/policies/releasestrat/
[boring]: https://github.com/google/boringssl/tree/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3
[boring-readme]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/README.md?plain=1#L5-L8
[boring-clear]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/ssl/ssl_lib.cc#L75-L81
[boring-alloc]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/crypto/mem.cc#L108-L116
[boring-secrets]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/include/openssl/ssl.h#L6060-L6069
[boring-groups]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/ssl/ssl_key_share.cc#L363-L371
[boring-ech]: https://github.com/google/boringssl/blob/f24cd3cd5e22fcfda0080cfe2da127db5b26e8d3/include/openssl/ssl.h#L4750-L4752
[awslc]: https://github.com/aws/aws-lc/tree/591e928a520dcd0a67c69c887010f83481dea6e3
[aws-geterr]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/ssl/ssl_lib.cc#L1336-L1349
[aws-alloc]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/crypto/mem.c#L87-L115
[aws-secrets]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L6568-L6574
[aws-groups]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/ssl/extensions.cc#L205-L212
[aws-ech]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L4380-L4382
[aws-readme]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/README.md?plain=1#L106-L110
[aws-versioning]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/VERSIONING.md?plain=1#L10-L14
[s2n]: https://github.com/aws/s2n-tls/tree/f916eceb97f8cb298264b1fedfbe6bca9813c9df
[s2n-cb]: https://github.com/aws/s2n-tls/blob/f916eceb97f8cb298264b1fedfbe6bca9813c9df/api/s2n.h#L1884-L1892
[s2n-alloc]: https://github.com/aws/s2n-tls/blob/f916eceb97f8cb298264b1fedfbe6bca9813c9df/api/s2n.h#L565-L573
[s2n-ktls]: https://github.com/aws/s2n-tls/blob/f916eceb97f8cb298264b1fedfbe6bca9813c9df/api/unstable/ktls.h#L120-L127
[rustls]: https://github.com/rustls/rustls/tree/2ca1df77470bf62c3ea8232de57baabf5a99e7c1
[rustls-port]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/manual/porting.rs#L7-L27
[rustls-secrets]: https://github.com/rustls/rustls/blob/2ca1df77470bf62c3ea8232de57baabf5a99e7c1/rustls/src/lib.rs#L403
[rustls-bench]: https://rustls.dev/perf/2026-03-07-report/
[rustls-threads]: https://rustls.dev/perf/2024-11-28-threading/
[rustlsffi]: https://github.com/rustls/rustls-ffi/tree/8e6a7e989a935605087643a2775727572644cd63
[rffi-read]: https://github.com/rustls/rustls-ffi/blob/8e6a7e989a935605087643a2775727572644cd63/librustls/src/connection.rs#L146-L171
[rffi-ech]: https://github.com/rustls/rustls-ffi/blob/8e6a7e989a935605087643a2775727572644cd63/librustls/src/client.rs#L501
[rffi-uaf]: https://github.com/rustls/rustls-ffi/security/advisories/GHSA-rc3f-4j82-cmrg
[mbed]: https://github.com/Mbed-TLS/mbedtls/tree/597f3930559bc7826fec0452b39cbabf7e73ccc1
[mbed-bio]: https://github.com/Mbed-TLS/mbedtls/blob/597f3930559bc7826fec0452b39cbabf7e73ccc1/include/mbedtls/ssl.h#L2197-L2201
[bear]: https://www.bearssl.org/gitweb/?p=BearSSL;a=tree;hb=7bea48e5e850ab4cafbe68d3765cdaba13a86d6f
[bear-engine]: https://www.bearssl.org/gitweb/?p=BearSSL;a=blob;f=inc/bearssl_ssl.h;hb=7bea48e5e850ab4cafbe68d3765cdaba13a86d6f#l1973
[bear-ver]: https://www.bearssl.org/gitweb/?p=BearSSL;a=blob;f=inc/bearssl_ssl.h;hb=7bea48e5e850ab4cafbe68d3765cdaba13a86d6f#l83
[ms-decrypt]: https://learn.microsoft.com/en-us/windows/win32/api/sspi/nf-sspi-decryptmessage
[ms-groups]: https://learn.microsoft.com/en-us/windows/win32/secauthn/tls-supported-groups-in-windows-11-24h2-and-later
[apple-st]: https://developer.apple.com/documentation/security/secure-transport
[apple-io]: https://developer.apple.com/documentation/security/sslsetiofuncs(_:_:_:)
[apple-trust]: https://developer.apple.com/documentation/security/sectrustevaluatewitherror(_:_:)
[curl-bio]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vtls/openssl.c#L649-L660
[curl-dep]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/docs/DEPRECATE.md?plain=1#L39-L40
[curl-apple]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vtls/apple.c#L252
[nix-aliases]: https://github.com/PetarKirov/nixpkgs/blob/b32e1eb268f8a32ec738297d6a0cc0374c184fa8/pkgs/top-level/aliases.nix#L416
[nix-wolf]: https://github.com/PetarKirov/nixpkgs/blob/b32e1eb268f8a32ec738297d6a0cc0374c184fa8/pkgs/top-level/aliases.nix#L2883
[nix-certs]: https://github.com/PetarKirov/nixpkgs/blob/b32e1eb268f8a32ec738297d6a0cc0374c184fa8/pkgs/development/libraries/openssl/3.5/use-etc-ssl-certs.patch#L10
[nix-certenv]: https://github.com/PetarKirov/nixpkgs/blob/b32e1eb268f8a32ec738297d6a0cc0374c184fa8/pkgs/development/libraries/openssl/3.5/nix-ssl-cert-file.patch#L10
[go-roots]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/crypto/x509/root_linux.go#L9-L17
[go-roots-android]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/crypto/x509/root_linux.go#L25-L32
[go-roots-bsd]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/crypto/x509/root_bsd.go#L10-L15
[go-win]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/crypto/x509/root_windows.go#L248-L250
[cr-0rtt]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/base/features.cc#L229
[cr-crlset]: https://github.com/chromium/chromium/blob/f961a7e59881aed2480ee40309ce95d74877e945/net/cert/cert_verify_proc.h#L92
[lnx-cmsg]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/tls.rst?plain=1#L169-L172
[lnx-rekey]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/networking/tls.rst?plain=1#L208-L220
[lnx-ulp]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/net/ipv4/tcp_ulp.c#L42-L48
[lnx-nosig]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/io_uring/net.c#L426
[cve-ktls]: https://www.cve.org/CVERecord?id=CVE-2026-145930
[cve-ktls2]: https://www.cve.org/CVERecord?id=CVE-2026-80904
[ha-stacks]: https://www.haproxy.com/blog/state-of-ssl-stacks
[le-ocsp]: https://letsencrypt.org/2025/08/06/ocsp-service-has-reached-end-of-life
[moz-crlite]: https://hacks.mozilla.org/2025/08/crlite-fast-private-and-comprehensive-certificate-revocation-checking-in-firefox/
[cab-47]: https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/
[rfc6066-sni]: https://www.rfc-editor.org/rfc/rfc6066#section-3
[rfc8470-4]: https://www.rfc-editor.org/rfc/rfc8470#section-4
[rfc9112-98]: https://www.rfc-editor.org/rfc/rfc9112#section-9.8
[rfc9113-921]: https://www.rfc-editor.org/rfc/rfc9113#section-9.2.1
[rfc9113-923]: https://www.rfc-editor.org/rfc/rfc9113#section-9.2.3
[rfc9525]: https://www.rfc-editor.org/rfc/rfc9525
[rfc9525-cn]: https://www.rfc-editor.org/rfc/rfc9525#section-2
[rfc9525-wild]: https://www.rfc-editor.org/rfc/rfc9525#section-6.3
[rfc9846]: https://www.rfc-editor.org/rfc/rfc9846
[rfc9846-ku]: https://www.rfc-editor.org/rfc/rfc9846#section-4.7.3
[rfc9846-replay]: https://www.rfc-editor.org/rfc/rfc9846#section-8
[rfc9846-ticket]: https://www.rfc-editor.org/rfc/rfc9846#appendix-C.4
[rfc9849]: https://www.rfc-editor.org/rfc/rfc9849
[rfc10024]: https://www.rfc-editor.org/rfc/rfc10024
