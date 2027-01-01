---
status: accepted
owner: sparkles:tls
reviewed: 2026-12-31
---

# `sparkles:tls` — Decisions

Each record states the question, the choice, what it costs and what would
reopen it. The measurements are in the
[TLS research](../../research/http/tls.md) and the
[platform survey](../../research/http/platforms.md).

## TLS-D1: Bind an established library (accepted)

**Choice:** OpenSSL 3.5, a long-term release, by default; AWS-LC as a build
choice; both tested. **Alternatives:** rustls through its C interface needs a
Rust toolchain on every platform and one more queue of plaintext. s2n-tls is
one more layer over the same primitives. A native D implementation would be the
least reviewed security code in any program that used it.

**Cost:** OpenSSL keeps about 59 KiB per idle connection where AWS-LC keeps
14, and its handshake takes about twice the time. **Reopen** when a server
with many idle connections matters more than sharing one library with the
other dependencies of a static program.

## TLS-D2: An engine, not a socket wrapper (accepted)

**Choice:** a custom memory transport over the caller's buffers. **Alternatives:**
the library's growing memory queue has no bound and costs one more copy each
way; giving it the socket does not work with completions.

**Cost:** about 60 lines of callback code that must keep a stable address, which
is why the engine lives behind an owning handle on the heap.

## TLS-D3: The system decides on macOS and Windows (accepted)

**Choice:** ask the operating system for its verdict. **Alternative:** copy its
roots into the TLS library. The copy loses the restrictions and the distrust
stored beside each root, and lacks roots that Windows fetches on demand.

**Cost:** a pause in the handshake and a job on a thread of its own kind
([TLV5](./SPEC.md#tlv5-paused-verdict)), 0.4 to 1.2 ms in the measured cases.

## TLS-D4: Trust on Android (accepted)

**Question:** the system's certificate directory is readable by an app, but does
not reflect certificates that the user added or disabled, nor the app's network
security configuration. The platform's trust manager does, and is reachable only
through the Java virtual machine that an app has and a command-line program in
`adb shell` has not.

**Choice:** use the trust manager when a virtual machine is present and the
directory otherwise, as [TLV3](./SPEC.md#tlv3-system-trust) says. The shim
belongs beside the existing Android glue.

**Confirmed by** a [run on the emulator](../../research/http/platforms.md#android-s-trust-manager)
with Android 16: native code reaches the trust manager without any Java in the
app, and a root that the user disabled is refused by it while the directory
still holds the file. It does not match the host name, which
[TLV2](./SPEC.md#tlv2-name-rules) therefore asks of the engine.

## TLS-D5: No revocation check of our own (accepted)

**Choice:** none on Linux and Android's directory path, and the system's on macOS
and Windows. Stapled responses cannot be required since the largest authority
stopped its responder, and the lists that browsers use are distribution channels
that a library does not have. The user documentation says so.

## TLS-D6: No kernel TLS

**Status:** accepted. It works with io_uring, but every record that is not data
needs its own control message, rekeying needs a recent kernel, and loading the
module needs a privilege. **Reopen** when serving large files over TLS shows
encryption and copying as the limit.

## TLS-D7: The stream adapter is a separate package (accepted)

`sparkles:tls` depends on the TLS library and `sparkles:base`, and on Android also on
`sparkles:android`, which holds the call into the platform's trust manager and is empty
elsewhere.
`sparkles:tls-event-horizon` holds `TlsStream`, the verdict jobs and the
handshake verbs. QUIC engines and other users of the engine then do not link the
event loop.
