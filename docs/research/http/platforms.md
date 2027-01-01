# Linux, macOS and Windows

What stands between `sparkles:event-horizon` plus a TLS binding as they are today and an HTTPS client that must work on all three systems. Almost everything here was established by running programs, not by reading.

| Field           | Value                                                                                                                                                                                                                                       |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Code tested     | `sparkles` at [`64eedfcde24b`][eh-tree]                                                                                                                                                                                                     |
| Linux           | x86_64, kernel 6.18                                                                                                                                                                                                                         |
| macOS           | arm64, macOS 27.2.1                                                                                                                                                                                                                         |
| Windows         | Cross-built for the MSVC ABI in `nix develop .#win32` (LDC 1.43.0), run under **Wine 11.0**. Native Windows only through the log of an existing CI run                                                                                      |
| Libraries built | OpenSSL 3.5.9, AWS-LC 5.12.0, brotli 1.2.0, zstd 1.5.7, all static for the MSVC ABI                                                                                                                                                         |
| Programs        | [`loop-verbs.d`](./platform-experiments/loop-verbs.d) · [`socket-semantics.d`](./platform-experiments/socket-semantics.d) · [`trust-store.d`](./platform-experiments/trust-store.d) · [`decompress.d`](./platform-experiments/decompress.d) |
| Elsewhere       | Missing verbs on all systems: [baseline](./sparkles-baseline.md#work-needed-below-http), [name resolution](./name-resolution.md). TLS design: [TLS](./tls.md). Linux detail: [kernel I/O](./kernel-io.md)                                   |

**Last reviewed:** December 31, 2026

---

## Overview

### The answer in short

- **No system lacks a building block.** TLS 1.3 handshakes, certificate verdicts, IPv4 exchanges, deadlines and all three decompressors ran on Linux and macOS and, cross-built, under Wine.
- **macOS has the most serious defects**, although its test suite is green. A send to a closed peer kills the process, every socket error is reported as "try again", and an accepted socket that nobody made non-blocking stops the whole loop.
- **Windows CI already covers the event loop.** `windows-latest` runs the tests of `event-horizon`, `event-horizon-sys` and `http` today. What it lacks is IPv6 connect and accept, UDP, a TLS library and a trust-store path.
- **IPv6 is missing on every system**, for three different reasons.
- **UDP works on Linux only.** HTTP/3 needs two new verbs on `kqueue` and on completion ports.
- **OpenSSL 3.5 can be cross-built for the MSVC ABI from Linux in 16 seconds**, but nixpkgs cannot do it for us: it takes a configuration target of about 25 lines.

### What counts as evidence

Wine is a separate implementation of Windows. It proves that code compiles, links, and calls the interfaces with acceptable arguments. It does not prove what Windows does. We found these differences:

| Subject                                               | Wine 11.0                                                                      | Windows                                                                                           |
| ----------------------------------------------------- | ------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------- |
| `TCP_NODELAY` on a new socket                         | On                                                                             | _"disabled (set to FALSE) by default"_ ([Microsoft][ms-tcp]). **Wine hides the Nagle stall**      |
| `TCP_MAXRT`                                           | Error 10042, not supported                                                     | [Documented][ms-tcp], in seconds                                                                  |
| `AcceptEx` on an IPv6 listener with our IPv4 socket   | Works                                                                          | Not checked. Our address lengths are below [the documented minimum][ms-acceptex]                  |
| `NtAssociateWaitCompletionPacket`                     | Not exported, which causes most of the 26 skips (child processes, some timers) | Runs in CI                                                                                        |
| `ROOT` certificate store                              | Filled from the host's bundle                                                  | Microsoft's program, updated by the system                                                        |
| SSL policy on an incomplete chain                     | Accepts it                                                                     | Refuses it, `0x800B0109`, seen in CI. Check the chain status as well, as [Go does][go-win-status] |
| SSL policy when the name is an IP address             | Refuses a certificate for that address                                         | Accepts it, seen in CI                                                                            |
| A `CERT_USAGE_MATCH` with its fields at wrong offsets | Accepts the chain                                                              | Refuses it: not valid for the usage                                                               |
| Closing with unread bytes                             | The peer never gets the answer (0 of 20)                                       | Not checked                                                                                       |

Nothing below is called working on Windows because it worked under Wine.

---

## What the event loop does today

The package's own tests, at the same commit:

| System  | How                                                  | Result                                                                                                                |
| ------- | ---------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| macOS   | `ci test`, on our Mac                                | `event-horizon` 308 passed, 13 skipped, 0 failed; `event-horizon-sys` 26 passed; `http` 4 passed                      |
| Windows | [CI run 50035964656][ci-run], `windows-latest`, read | `event-horizon` 181 passed, 2 skipped, 0 failed; `event-horizon-sys` 18 passed; `http` 4 passed (message parser only) |
| Wine    | Cross-built, `--no-runner`                           | 156 passed, 26 skipped, 1 failed: a directory-watch test that passes on Windows and does not concern HTTP             |

The macOS skips are the Linux futex path (6), `SOCK_SEQPACKET` (4), pseudo-terminals (2) and cgroups (1). None concerns sockets.

Those suites pass because they do not ask the questions an HTTP client asks. `loop-verbs.d` does. The table is the state before [event-horizon's networking](../../specs/event-horizon/networking.md) was implemented; the program follows the current interface, and on Linux it now reports no gap.

| Check                                                         | Linux     | macOS                                   | Wine                                     |
| ------------------------------------------------------------- | --------- | --------------------------------------- | ---------------------------------------- |
| IPv4 listen, connect, accept, send, receive                   | ok        | ok                                      | ok                                       |
| Half-close, then an answer (raw `shutdown`; there is no verb) | ok        | ok                                      | ok                                       |
| Deadline on a parked receive, connection usable afterwards    | ok        | ok                                      | ok                                       |
| Deadline on a parked accept                                   | ok        | ok                                      | ok                                       |
| Timers of 1 to 10 ms, worst lateness                          | 0.2 ms    | 3.9 ms                                  | 0.1 ms                                   |
| `getaddrinfo` on the blocking pool                            | ok        | ok                                      | ok                                       |
| Refused connection and port in use name their cause           | ok        | ok                                      | ok                                       |
| `RingNet` connect and listen on `::1`                         | **fails** | **fails**                               | **fails**, and the error is a bare `EIO` |
| The connect verb on an IPv6 socket                            | ok        | ok                                      | **`EINVAL`**                             |
| `sendTo` and `recvFrom` (UDP)                                 | ok        | **not implemented**                     | **not implemented**                      |
| Send to a peer that has gone returns an error                 | ok        | **3 `SIGPIPE` raised**, then `EAGAIN`   | ok                                       |
| A reset connection is reported as reset                       | ok        | **`EAGAIN`**                            | ok                                       |
| 16 MiB from an accepted socket                                | ok        | **blocks the loop's thread** (over 5 s) | ok                                       |

### macOS: four defects in one file

All are in [`backend/kqueue.d`][kq], and each is a few lines.

1. **Every error becomes `EAGAIN`.** [`syscallResult`][kq-result] turns any negative return into `-EAGAIN` without reading `errno`. It wraps receive, send, read, write and accept. A client therefore cannot tell a reset from a retry, and the [replay rules](./concepts.md#replay-and-retry) need exactly that difference.
2. **`send` is called [with no flags][kq-send].** By default the signal ends the process. `MSG_NOSIGNAL` exists on macOS ([`0x80000`][xnu-nosignal]) and suppressed the signal for `send` and `sendmsg` in our test, so the fix is the same as on Linux. `SO_NOSIGPIPE` also works, covers `write`, and is inherited by accepted sockets.
3. **[An accepted socket][kq-send] is never made non-blocking.** Only [connect][kq-connect] sets `O_NONBLOCK`. A server that sends more than the socket buffer holds stops every connection on that loop until this peer reads. Setting the flag on the accepted socket made the same transfer finish in 29 sends.
4. **Sockets are not close-on-exec.** macOS refuses `SOCK_CLOEXEC` in `socket()` (error 43) and its SDK has no `accept4`, so `fcntl` is needed after each `socket` and `accept`. A child process started between the two calls still inherits the socket.

### Windows: IPv4 is written into the backend

1. **Connect.** `ConnectEx` needs [a bound socket][ms-connectex], and the backend [binds the IPv4 wildcard][iocp-connect] whatever the socket's family. It also ignores the failure of that `bind`, so the caller sees `EINVAL` from the next call.
2. **Accept.** `AcceptEx` takes a socket created in advance, and ours is [always `AF_INET`][iocp-accept]. The address lengths are 32 bytes each, but must be _"at least 16 bytes more than the maximum address length"_ ([Microsoft][ms-acceptex]): 44 for IPv6. The [64-byte buffer][iocp-buf] must grow to 88.
3. **Error codes.** [`winErrno`][iocp-errno] has no entry for `WSAEAFNOSUPPORT` (10047), so an unsupported family reads as an I/O error. The numbers it returns are the C runtime's (`ECONNREFUSED` is 107), so compare with the constants, never with Linux numbers.
4. **Inheritable handles.** [`RingNet`][win-ringnet] uses `socket()`, whose handles a child process inherits. `WSASocketW` with `WSA_FLAG_NO_HANDLE_INHERIT` does not have the problem.

`SO_UPDATE_ACCEPT_CONTEXT` and `SO_UPDATE_CONNECT_CONTEXT` [are already set][iocp-update], which half-close and socket options depend on.

---

## Sockets: the same request, three interfaces

### IPv6 addresses

| Property                      | Linux         | macOS                            | Windows                                         |
| ----------------------------- | ------------- | -------------------------------- | ----------------------------------------------- |
| First two bytes of an address | 16-bit family | One byte length, one byte family | 16-bit family                                   |
| `AF_INET6`                    | 10            | 30                               | 23                                              |
| `IPV6_V6ONLY` on a new socket | Off           | Off                              | **On** ([documented][ms-ipv6], seen under Wine) |

[`ipv4()`][ipv4] writes the family as a 16-bit number everywhere. On macOS that puts the family where the length belongs. IPv4 still connects, but **the same layout with an IPv6 address fails** with error 47. The address type needs a layout per system before `ipv6()` is written. A listener should set `IPV6_V6ONLY` itself instead of accepting three defaults.

### Options, writes and closing

| Need                             | Linux                                                        | macOS                                                     | Windows                                                                 |
| -------------------------------- | ------------------------------------------------------------ | --------------------------------------------------------- | ----------------------------------------------------------------------- |
| No Nagle delay                   | `TCP_NODELAY`, off by default, inherited by accepted sockets | Same                                                      | Same option, [off by default][ms-tcp]; inheritance seen under Wine only |
| Several buffers in one send      | `sendmsg` with an `iovec` array                              | Same                                                      | `WSASend` with a `WSABUF` array                                         |
| Half-close                       | `shutdown(SHUT_WR)`                                          | Same                                                      | `shutdown(SD_SEND)`                                                     |
| No signal on a dead peer         | `MSG_NOSIGNAL`                                               | `MSG_NOSIGNAL` or `SO_NOSIGPIPE`                          | No signals                                                              |
| Non-blocking                     | Not needed by `io_uring`; accepted sockets do not inherit it | **Needed**; accepted sockets inherit it from the listener | Needed for [sends with an exact count](./kernel-io.md#other-systems)    |
| Not inherited by children        | `SOCK_CLOEXEC`                                               | `fcntl` afterwards                                        | `WSA_FLAG_NO_HANDLE_INHERIT`                                            |
| Keepalive: idle, interval, count | Options 4, 5, 6                                              | `0x10`, `0x101`, `0x102`                                  | 3, 17, 16; [Windows 10 1709, count 1703][ms-tcp]                        |

The gathering send delivered both pieces in one read of the peer on all three.

Closing a socket with unread request bytes sent a reset everywhere. The answer written before it was readable 20 of 20 times on Linux and macOS and never under Wine. [Lingering close](./kernel-io.md#closing-without-losing-the-response) is right on all systems, but we only have a reason to fear losing the answer on Windows, and no measurement there.

### A peer that goes silent

| System  | Option                                    | Peer stops reading                                | Peer unreachable |
| ------- | ----------------------------------------- | ------------------------------------------------- | ---------------- |
| Linux   | `TCP_USER_TIMEOUT`, ms                    | Ends with `ETIMEDOUT`, 2.4 s for a limit of 2 s   | Not tested       |
| macOS   | [`TCP_RXT_CONNDROPTIME`][xnu-droptime], s | **Still connected after 8 s with a limit of 2 s** | Not tested       |
| Windows | [`TCP_MAXRT`][ms-tcp], s                  | Not checked; Wine refuses the option              | Not checked      |

A test with an unreachable peer needs a firewall rule or a network namespace, therefore root.

So there is no portable kernel option that bounds a stalled write. **The bound must be our own deadline on the send**, which is needed anyway. The kernel options are an addition for idle pooled connections.

### Name resolution

`getaddrinfo` on the [blocking pool](./name-resolution.md#getaddrinfo-on-a-pool) works on all three systems today, and is enough for a first release. Two details differ:

- Without a socket type, each address comes back three times on Linux and twice on macOS. Always pass `SOCK_STREAM`.
- `EAI_NONAME` is −2 on Linux and 8 on macOS. Map the codes per system.

Its weakness is that [a lookup cannot be cancelled](./name-resolution.md#why-the-blocking-pool-is-not-enough), so a slow one keeps its thread. Unlike glibc, the other two systems have an answer that uses no thread and still asks the system's own resolver:

| System  | Interface                                                   | What we ran                                                                                                                                         |
| ------- | ----------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| macOS   | `DNSServiceGetAddrInfo` gives a descriptor for `kqueue`     | Both addresses of `localhost` in one wake-up; ending the lookup took 0.01 ms                                                                        |
| Windows | [`GetAddrInfoExW`][ms-gaie] with an `OVERLAPPED`, Windows 8 | Under Wine: pending, then two addresses. `GetAddrInfoExCancel` is documented and was not run. Completion was awaited through an event, not our port |

Both are a later improvement behind the same resolver interface.

---

## A TLS library for Windows

### Getting one

| Source                              | OpenSSL 3.5                                                                               | AWS-LC                                                    |
| ----------------------------------- | ----------------------------------------------------------------------------------------- | --------------------------------------------------------- |
| nixpkgs, MSVC cross target          | Evaluation fails: _"Not sure what configuration to use for x86_64-pc-windows-msvc"_       | Not tried                                                 |
| nixpkgs, MinGW cross target         | Exists (3.5.9), but it is the other ABI                                                   | Not tried                                                 |
| OpenSSL's own `VC-WIN64A`, on Linux | `Configure` refuses: _"This perl implementation doesn't produce Windows like paths"_      | n/a                                                       |
| **From source in `.#win32`**        | **15.5 s** with the target below: `libcrypto.a` 11.8 MB, `libssl.a` 2.2 MB, with assembly | **16.9 s** with CMake, Ninja, `clang-cl`, NASM, `llvm-rc` |
| vcpkg, on Windows                   | [3.5.10][vcpkg-ossl], both in the current port and in the revision on the CI image        | No port                                                   |
| Preinstalled on `windows-latest`    | [3.6.5][runner-ossl], not the 3.5 long-term line                                          | No                                                        |

**Recommendation: static everywhere on Windows.** A shipped program then needs no DLL beside it, and the tests cannot pick up another copy of OpenSSL from `PATH`. Use the source build in the cross shell, and vcpkg on the CI runner with its [`x64-windows-static`][vcpkg-triplet] triplet and a binary cache. LDC for Windows links the static C runtime by default, and a library built for the dynamic one (`x64-windows-static-md`) fails to link there with undefined `__imp_` symbols. The cross shell's LDC links the dynamic runtime, which is why the target below differs. A release-only build of OpenSSL by vcpkg took 3.4 minutes on `windows-latest`.

The configuration target for the cross build, which belongs in a Nix package:

```perl
my %targets = (
    "cross-msvc-x64" => {
        inherit_from   => [ "BASE_unix" ],   # the make template, not nmake
        CC => "clang", AR => "llvm-ar", RANLIB => "true", CFLAGS => "-O2",
        # plus -isystem for the SDK's crt, ucrt, um and shared headers
        cflags         => "--target=x86_64-pc-windows-msvc -fms-compatibility -fms-extensions",
        cppflags       => "-D_MT -D_DLL",    # the dynamic C runtime, as LDC links it
        defines        => [ "OPENSSL_SYS_WIN32", "WIN32_LEAN_AND_MEAN", "UNICODE", "_UNICODE",
                            "_CRT_SECURE_NO_DEPRECATE", "_WINSOCK_DEPRECATED_NO_WARNINGS" ],
        lib_cppflags   => "-DL_ENDIAN",
        sys_id         => "WIN64A",
        bn_ops         => "SIXTY_FOUR_BIT",
        asm_arch       => "x86_64",
        perlasm_scheme => "mingw64",         # clang assembles it; no NASM
        thread_scheme  => "winthreads",
        dso_scheme     => "win32",
    },
);
```

Configure with `no-shared no-module no-tests no-apps no-docs no-legacy no-dso`, unset `CC` first (the environment wins over the target), and link `ws2_32 crypt32 advapi32 user32 gdi32`. This combination is ours, not one OpenSSL supports or tests. Before shipping with it, run OpenSSL's own test suite on Windows against it, or ship the vcpkg build.

### ImportC against its headers

ImportC reads OpenSSL's headers for Windows, with these differences from Linux:

- **C `long` is 32 bits.** OpenSSL's error codes are `unsigned long`, its `BIO` control callback takes and returns `long`. D's `long` is 64 bits. Every such parameter must be `c_long` or `c_ulong` in D. The compiler caught some of ours; a callback assigned through a cast would be silent.
- **`openssl/ssl.h` includes all of `windows.h`** through `e_ostime.h`. ImportC then emits inline functions that use compiler intrinsics (`_umul128`, `__readgsqword`), which do not link. Predefining `OPENSSL_E_OSTIME_H` and declaring `struct timeval` avoids it.
- `time` is an inline function in Microsoft's header and collides with druntime's. Call `_time64`.

With these changes, [the TLS experiments](./tls.md#the-interface-three-ways-to-feed-libssl) ran under Wine. `memory-handshake.d` held every claim with OpenSSL 3.5.9 and with AWS-LC 5.12.0: TLS 1.3 with `X25519MLKEM768`, TLS 1.2, resumption and [ALPN](./concepts.md#alpn). `verify-hostname.d` gave every expected verdict with OpenSSL. The memory-only interface is why: the library never touches a socket, so nothing in it depends on Winsock. Both programs also passed on macOS.

Not done: a TLS connection over an `event-horizon` socket on Windows.

---

## Who decides whether a certificate is trusted

| System  | Where the roots are                                                                                                              | Who should decide                                                                                        |
| ------- | -------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| Linux   | A bundle file; the path differs per distribution. Go tries [six][go-linux]                                                       | The TLS library                                                                                          |
| macOS   | 151 roots in the system keychain. `/etc/ssl/cert.pem` exists with 123, and knows nothing of the user's own additions or distrust | `SecTrustEvaluateWithError`                                                                              |
| Windows | The `ROOT` store                                                                                                                 | `CertGetCertificateChain`, its chain status, then `CertVerifyCertificateChainPolicy` with the SSL policy |

`trust-store.d` runs these calls with a private authority. All verdicts were as expected:

| Case                          | macOS                          | Wine                         |
| ----------------------------- | ------------------------------ | ---------------------------- |
| Trusted authority, right name | Trusted, 0.65 ms, then 0.41 ms | Trusted, 1.2 ms, then 1.1 ms |
| Trusted authority, wrong name | Refused, −67602                | Refused, `0x800B010F`        |
| Authority not trusted         | Refused, −25318                | Refused, partial chain       |

**Do not use OpenSSL's `winstore` for this.** It looks roots up by name in `ROOT` and hands them to OpenSSL ([source][ossl-winstore]). Windows also stores restrictions beside a certificate: purposes it may serve, name constraints, a changed expiry date. The documentation says of them:

> Such constraints are not checked by this OSSL_STORE implementation, and thereby not honoured.
>
> — [`OSSL_STORE-winstore.pod`][ossl-winstore-doc], OpenSSL 3.5.9

Copying the store has a second cost: the application takes over Microsoft's distrust decisions. curl's code for it carries [a list of names to skip][curl-blocklist], because _"OpenSSL does not check Microsoft's blocklist"_. The system may also fetch third-party roots [from Windows Update][ms-chain] while it builds a chain, so a copy of the store can lack a root that Windows would accept.

What others do:

| Client                     | macOS                                                         | Windows                                                                                     |
| -------------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| Go                         | [`SecTrustEvaluateWithError`][go-darwin]                      | [`CertGetCertificateChain`][go-win] and the SSL policy                                      |
| `rustls-platform-verifier` | Security framework                                            | [`CertGetCertificateChain`][rpv-win], revocation of the server's certificate, 10 s in total |
| curl with OpenSSL          | OpenSSL first, [Security framework if that fails][curl-apple] | Copies the store into OpenSSL                                                               |

### Keep it off the loop

The Windows call can go to the network: for revocation the default is [15 seconds per address][ms-chain], or 20 in total with the accumulative flag. It must run on the blocking pool. Both libraries can pause a handshake for that:

| Library | Callback                                                                            | The handshake returns                             |
| ------- | ----------------------------------------------------------------------------------- | ------------------------------------------------- |
| OpenSSL | [`SSL_CTX_set_cert_verify_callback`][ossl-cb], [`SSL_set_retry_verify`][ossl-retry] | [`SSL_ERROR_WANT_RETRY_VERIFY`][ossl-want]        |
| AWS-LC  | [`SSL_CTX_set_custom_verify`][awslc-verify] returning `ssl_verify_retry`            | [`SSL_ERROR_WANT_CERTIFICATE_VERIFY`][awslc-want] |

[`paused-verdict.d`](./tls-experiments/paused-verdict.d) runs them, with TLS 1.2 and 1.3, against OpenSSL 3.5.9 and AWS-LC 5.12.0. Both behave as an engine needs:

- The pause is a result of its own. Repeating the call without a verdict gives it again, leaves no error behind and sends nothing.
- The peer's chain can be read during the pause. OpenSSL keeps certificates as objects, so its DER form is copied out, without an allocation, and cannot be lent.
- A refusal ends the handshake with the alert that the verdict chose, and the server receives it.
- A resumed session asks for no verdict, so a session must never be offered under another trust.
- A connection dropped during the pause gives back all of its memory.

Two traps of OpenSSL: the callback that wants to pause must **return 1**, the value that means "accepted", after calling `SSL_set_retry_verify`; with −1 the handshake fails. So a pause whose flag was not set is an acceptance. And the alert cannot be named: it follows from an X.509 error code, some of which share an alert.

The names differ, so they belong behind one function in `sparkles:tls`.

### Android's trust manager

An Android app has a file directory of roots and a Java class that decides. [`android-verdict.d`](../../../libs/tls-event-horizon/examples/android-verdict.d) calls the class, `X509TrustManagerExtensions`, from native code in an app without any Java of its own. On the emulator with Android 16 (API level 36), without a network:

| Case                                               | Verdict                                                  |
| -------------------------------------------------- | -------------------------------------------------------- |
| A root of the system's own store                   | Trusted                                                  |
| A leaf under an authority the system does not know | Refused, "Trust anchor for certification path not found" |
| The same leaf, the authority added for this call   | Trusted, median 1.8 ms                                   |
| The same, asked for **another host name**          | **Trusted**                                              |

- **The name is not part of the answer.** The host selects pinned keys and the app's network configuration. Unlike on macOS and Windows, whoever asks must match the name against the certificate too.
- **The directory misses what the user decided.** With one root disabled in the system, as its settings do, both directories (`/system/etc/security/cacerts` and, since Android 14, `/apex/com.android.conscrypt/cacerts`) still held 149 files, and the trust manager accepted 148 roots.
- The class takes no time to judge at.
- The call belongs on a real thread, because the Java machine checks the bounds of the stack and a fiber's stack is not the thread's.

---

## Decompression

| Library | In the repository                                            | Linux and macOS dev shells | macOS itself | Windows                                    |
| ------- | ------------------------------------------------------------ | -------------------------- | ------------ | ------------------------------------------ |
| zlib    | Through Phobos' `etc.c.zlib` (1.3.1), used by [`png.d`][png] | 1.3.2                      | Yes          | Comes with Phobos                          |
| brotli  | Not bound                                                    | 1.2.0                      | **No**       | Static CMake build works; vcpkg has a port |
| zstd    | Not bound                                                    | 1.5.7                      | **No**       | Static CMake build works; vcpkg has a port |

Both new libraries together cross-build in about 5 seconds. nixpkgs has static packages of both, and of OpenSSL 3.5.9, for Linux and macOS, so linking them statically is possible on all three systems. For macOS it is required, or the program works only where Nix or Homebrew installed them. `decompress.d` links for Windows with:

```bash
win32-ldc2 -O2 -g -preview=in decompress.d \
    -Lbrotlidec.lib -Lbrotlienc.lib -Lbrotlicommon.lib -Lzstd_static.lib
```

### Memory is the design question

Peak memory of one decoder, identical on all three systems:

| Coding | Window                     | 4 KiB body | 32 MiB body                           | Allocations, 32 MiB |
| ------ | -------------------------- | ---------- | ------------------------------------- | ------------------- |
| gzip   | 32 KiB                     | 7.0 KiB    | 39 KiB                                | 2                   |
| brotli | 2^16                       | 32 KiB     | 413 KiB                               | 3078                |
| brotli | 2^22                       | 32 KiB     | 6.0 MiB                               | 1545                |
| brotli | 2^24, the format's maximum | 32 KiB     | **24 MiB**                            | 1547                |
| zstd   | 2^17                       | 94 KiB     | 606 KiB                               | 2                   |
| zstd   | 2^23                       | 94 KiB     | 8.5 MiB                               | 2                   |
| zstd   | 2^25                       | 94 KiB     | Refused with `ZSTD_d_windowLogMax` 23 | n/a                 |

The **server** picks the window. Accepting `br` therefore means accepting up to 24 MiB per response being decoded.

- **zstd has a limit in both the standard and the library.** [RFC 9659][rfc9659]: decoders MUST support 8 MB and encoders MUST NOT need more. The library's own default is [2^27][zstd-limit], so `ZSTD_d_windowLogMax` must be set to 23.
- **brotli has neither.** Our binding must read the window size from the stream's first bits and refuse a size above a configured limit, or count the bytes in the allocation hook and fail there. The second is simpler and holds for all three libraries.
- Both take allocation hooks, so decoders can draw on a per-loop pool. brotli's 1500 to 3000 calls per large body must hit that pool, or the "no allocation once warm" rule fails. zstd's hook for a decoder is [in the static-linking part of its interface][zstd-advanced], another reason to link it statically.
- The memory bound per connection has to count decoders. On HTTP/2 each stream has its own.

---

## What CI covers

| Job                                   | Today                                                                                                                               | To add                                                                                                              |
| ------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `test (aarch64-darwin)`               | Every package's tests, so a new package is covered at once                                                                          | Only the tests themselves. The Nix shell has all libraries                                                          |
| [`platform (x86_64-windows)`][ci-win] | [24 packages][ci-list], each twice, without Nix. `event-horizon`, `event-horizon-sys` and `http` are among them. 19.5 of 40 minutes | OpenSSL, brotli and zstd from vcpkg with a cache; `tls` on the list                                                 |
| Wine                                  | Nothing                                                                                                                             | Optional: compiling the client in `.#win32` on Linux finds `long` and import errors early, without a Windows runner |

- The Windows job uses LDC 1.42.0, the cross shell 1.43.0.
- `http`'s Windows tests cover the parser alone, because [the server module is Linux only](./sparkles-baseline.md).
- `ci/test-windows.sh` leaves out packages that find C libraries with `pkg-config`. `sparkles:tls` would be the first with a C library there, so the script needs an install step and the library paths. Time is available, but a cold OpenSSL build on that runner was not measured.
- The repository's two Wine scripts, `verify-iocp-wine.sh` and `verify-iocp-loop-wine.sh`, no longer compile: they name paths that moved. No job runs them. With the paths corrected, the loop script passes and the other stops at the export Wine lacks.

---

## Capability table

"ran" is our own run on that system, "Wine" a run under Wine, "CI" the log of a native Windows run, "read" documentation or source. A dash means not checked.

| Capability                                   | Linux                      | macOS                           | Windows                                               | Evidence (Linux / macOS / Windows) |
| -------------------------------------------- | -------------------------- | ------------------------------- | ----------------------------------------------------- | ---------------------------------- |
| `event-horizon` test suite                   | Not rerun here             | Passes                          | Passes                                                | — / ran / CI                       |
| IPv4 connect, accept, send, receive          | Works                      | Works                           | Works                                                 | ran / ran / Wine, CI               |
| Deadlines and cancellation                   | Works                      | Works                           | Works                                                 | ran / ran / Wine, CI               |
| Blocking pool, `getaddrinfo`                 | Works                      | Works                           | Works                                                 | ran / ran / Wine                   |
| Correct error after a failed send or receive | Works                      | **Broken**                      | Works                                                 | ran / ran / Wine                   |
| No `SIGPIPE`                                 | Works                      | **Broken**                      | Has no signals                                        | ran / ran / read                   |
| Large send on an accepted socket             | Works                      | **Blocks the loop**             | Works                                                 | ran / ran / Wine                   |
| IPv6 through `RingNet`                       | **Missing**                | **Missing**, and address layout | **Missing**                                           | ran / ran / Wine                   |
| IPv6 through the connect and accept verbs    | Works                      | Works                           | **Connect broken**, accept wrong by the documentation | ran / ran / Wine, read             |
| UDP verbs                                    | Works                      | **Missing**                     | **Missing**                                           | ran / ran / Wine                   |
| `TCP_NODELAY`                                | System has it, no verb     | System has it, no verb          | System has it, no verb                                | ran / ran / Wine, read             |
| Gathering send, half-close                   | System has it, no verb     | System has it, no verb          | System has it, no verb                                | ran / ran / Wine                   |
| Kernel limit on a stalled peer               | Works                      | Does not cover it               | —                                                     | ran / ran / not checked            |
| Lookup without a thread                      | No system interface tested | `DNSServiceGetAddrInfo`         | `GetAddrInfoExW`                                      | — / ran / Wine                     |
| Static OpenSSL 3.5                           | nixpkgs                    | nixpkgs                         | Own target, or vcpkg                                  | read / read / ran (vcpkg: read)    |
| AWS-LC                                       | nixpkgs                    | nixpkgs                         | Own CMake build                                       | read / read / ran                  |
| TLS handshake in memory                      | Works                      | Works                           | Works                                                 | ran / ran / Wine                   |
| TLS over an `event-horizon` socket           | [Measured](./tls.md)       | —                               | —                                                     | read / not checked / not checked   |
| System's verdict on a certificate            | Has none; bundle           | Works                           | Works                                                 | ran / ran / Wine                   |
| Paused handshake for that verdict            | —                          | —                               | —                                                     | read / read / read                 |
| gzip, brotli, zstd                           | Work                       | Work, need static linking       | Work, static                                          | ran / ran / Wine                   |

## Work, in order

| #   | Work                                                                                                                                                                              | Guarded by                                                                                |
| --- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| 1   | `kqueue`: return the real `errno`, pass `MSG_NOSIGNAL`, make accepted sockets non-blocking and close-on-exec. Independent of HTTP, can land now                                   | `test (aarch64-darwin)`, with the checks of `loop-verbs.d` as unit tests                  |
| 2   | IPv6: address layout per system, `RingNet` by family, `ConnectEx` bind and `AcceptEx` socket and lengths by family, the missing error codes, handles that children do not inherit | Both platform test jobs, over `::1`. **Wine is not enough** for `AcceptEx`                |
| 3   | Verbs: `TCP_NODELAY`, keepalive, gathering send, half-close, with one meaning on all systems                                                                                      | All test jobs; the option read back                                                       |
| 4   | Resolver on the blocking pool, with codes mapped per system                                                                                                                       | All test jobs, `localhost` and an invalid name                                            |
| 5   | `sparkles:tls` with a memory interface, `c_long` throughout. OpenSSL from a Nix package in `.#win32`, from vcpkg in CI                                                            | Linux and macOS test jobs; `platform (x86_64-windows)` with `tls` added                   |
| 6   | System verdict on macOS and Windows through the paused handshake and the blocking pool; bundle search on Linux                                                                    | macOS and Windows jobs, private authority as in `trust-store.d`, no network               |
| 7   | HTTPS client over the loop, end to end against our own server                                                                                                                     | All three. The server module must stop being Linux only, or a small test server is needed |
| 8   | brotli and zstd bindings: static, pooled allocation, a byte limit                                                                                                                 | All three, with a 2^24 window that must be refused                                        |
| 9   | UDP on `kqueue` and completion ports, before HTTP/3                                                                                                                               | macOS and Windows jobs; `loop-verbs.d` already asks                                       |
| 10  | Lookups without threads: `DNSServiceGetAddrInfo`, `GetAddrInfoExW`                                                                                                                | macOS and Windows jobs, including cancellation                                            |

Items 1 to 3 change `event-horizon` only and need no decision about TLS.

## Not verified

- **Native Windows was not used by us.** Everything marked Wine needs the CI job, first of all `AcceptEx` with IPv6, closing with unread bytes, `TCP_MAXRT` and the chain verdicts.
- Unreachable peers: no system was tested, because it needs root.
- The vcpkg build, and any build with Microsoft's own compiler.
- Windows on Arm, macOS on x86_64.
- Certificate revocation, and system verdicts for a real public site: no program here uses the network.
- `misuse.d` from the TLS experiments was not built for Windows.

## Sources

Our programs run on Linux and macOS with `ci run <file>`. For Windows, compile them in `nix develop .#win32` with `win32-ldc2` and the include paths of the packages they name. Sources of other projects are pinned to the commit read; Microsoft's pages were read on December 31, 2026.

<!-- References -->

[eh-tree]: https://github.com/PetarKirov/sparkles/tree/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon
[kq]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d
[kq-result]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d#L905-L906
[kq-send]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d#L816-L827
[kq-connect]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/kqueue.d#L344-L349
[iocp-connect]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/iocp.d#L900-L904
[iocp-accept]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/iocp.d#L861-L877
[iocp-buf]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/iocp.d#L376
[iocp-errno]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/iocp.d#L195-L227
[iocp-update]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/backend/iocp.d#L1206-L1221
[win-ringnet]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/live_windows.d#L918-L952
[ipv4]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/net.d#L30-L67
[png]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/image/src/sparkles/image/png.d
[ci-run]: https://github.com/PetarKirov/sparkles/actions/runs/50035964656
[ci-win]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/.github/workflows/ci.yml#L772-L810
[ci-list]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/ci/test-windows.sh#L49-L74
[xnu-nosignal]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/sys/socket.h#L637
[xnu-droptime]: https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/netinet/tcp.h#L235-L236
[ossl-winstore]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/providers/implementations/storemgmt/winstore_store.c#L71-L88
[ossl-winstore-doc]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/doc/man7/OSSL_STORE-winstore.pod#L41-L56
[ossl-cb]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/include/openssl/ssl.h.in#L1790
[ossl-retry]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/include/openssl/ssl.h.in#L2220
[ossl-want]: https://github.com/openssl/openssl/blob/45e844fa2a14ec92d146bd8f5778ac130b6625fb/include/openssl/ssl.h.in#L1221
[awslc-verify]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L3072-L3091
[awslc-want]: https://github.com/aws/aws-lc/blob/591e928a520dcd0a67c69c887010f83481dea6e3/include/openssl/ssl.h#L511-L516
[vcpkg-ossl]: https://github.com/microsoft/vcpkg/blob/76722a1eb383175d39e3e55a12ed675a64d3eb41/ports/openssl/vcpkg.json#L3
[vcpkg-triplet]: https://github.com/microsoft/vcpkg/blob/76722a1eb383175d39e3e55a12ed675a64d3eb41/triplets/x64-windows-static.cmake
[runner-ossl]: https://github.com/actions/runner-images/blob/ee7766760ec4dcad9825b79ea11308b97c25c89f/images/windows/Windows2025-VS2026-Readme.md#L79
[curl-blocklist]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vtls/openssl.c#L2880-L2893
[curl-apple]: https://github.com/curl/curl/blob/eae1026b77ead7f33425e03b678f4afe42a10294/lib/vtls/openssl.c#L4867-L4876
[go-linux]: https://github.com/golang/go/blob/792854237a616b214044f383ba7c6de98cecd1c6/src/crypto/x509/root_linux.go#L9-L17
[go-darwin]: https://github.com/golang/go/blob/792854237a616b214044f383ba7c6de98cecd1c6/src/crypto/x509/root_darwin.go#L51-L70
[go-win]: https://github.com/golang/go/blob/792854237a616b214044f383ba7c6de98cecd1c6/src/crypto/x509/root_windows.go#L248-L250
[go-win-status]: https://github.com/golang/go/blob/792854237a616b214044f383ba7c6de98cecd1c6/src/crypto/x509/root_windows.go#L92-L96
[rpv-win]: https://github.com/rustls/rustls-platform-verifier/blob/3394da20674614b1d4b6f9c872e010d9cb3adb14/rustls-platform-verifier/src/verification/windows.rs#L463-L497
[zstd-limit]: https://github.com/facebook/zstd/blob/9943ea1f2693dc150750b9b90ab728544431091d/lib/zstd.h#L1527-L1530
[zstd-advanced]: https://github.com/facebook/zstd/blob/9943ea1f2693dc150750b9b90ab728544431091d/lib/zstd.h#L2103
[rfc9659]: https://www.rfc-editor.org/rfc/rfc9659#section-3
[ms-tcp]: https://learn.microsoft.com/en-us/windows/win32/winsock/ipproto-tcp-socket-options
[ms-ipv6]: https://learn.microsoft.com/en-us/windows/win32/winsock/ipproto-ipv6-socket-options
[ms-acceptex]: https://learn.microsoft.com/en-us/windows/win32/api/mswsock/nf-mswsock-acceptex
[ms-connectex]: https://learn.microsoft.com/en-us/windows/win32/api/mswsock/nc-mswsock-lpfn_connectex
[ms-gaie]: https://learn.microsoft.com/en-us/windows/win32/api/ws2tcpip/nf-ws2tcpip-getaddrinfoexw
[ms-chain]: https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/nf-wincrypt-certgetcertificatechain
