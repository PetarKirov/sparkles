---
status: accepted
owner: sparkles:tls
reviewed: 2026-12-31
---

# `sparkles:tls` — Specification

## Abstract

`sparkles:tls` gives a Sparkles program encrypted, authenticated connections
over any byte stream. It drives an established TLS library, OpenSSL by default
or AWS-LC, as an engine that takes bytes and returns bytes: it never touches a
socket, never waits, and never calls back into the program. By default,
certificates are checked against those the operating system trusts; a peer's
name cannot be left unchecked by accident, and the end of a connection says
whether the peer ended it or the transport was cut. It knows nothing of HTTP.

## Introduction

A program that speaks to the internet needs TLS, and writing TLS is not
something a project should do on the side. The established libraries are good at
the protocol and awkward at the edges. Their traditional interface owns the
socket and blocks, or reports "would block" to a loop that waits for sockets to
be ready, while the Sparkles loop reports completed operations. Their error
state belongs to a thread, while Sparkles runs many fibers per thread. Several
of their defaults turn a forgotten call into a connection that accepts any
certificate.

The [TLS research](../../research/http/tls.md) documents these edges for OpenSSL
and AWS-LC. This library is the layer that removes them. Its centre is an engine
in the [sans-I/O](../../glossary.md#sans-io) shape: the caller hands over
received ciphertext and receives plaintext, or the reverse, and is told whether
the engine needs more received bytes or has bytes to send. An adapter for
`sparkles:event-horizon` turns the engine and a stream into an encrypted stream
with the same operations.

The library exposes a small set of choices: which trust, which name, which
application protocols, whether a certificate is presented. Protocol versions,
ciphers and groups follow the TLS library's own defaults with TLS 1.2 as the
floor, because a list written here would age. QUIC takes only the handshake and
the keys from TLS and protects its packets itself, so it has an interface of its
own with the same configuration.

Out of scope are a TLS implementation of our own, which would need years of
review; issuing certificates, which is another protocol; and a trust list
shipped with the library, which would age with the program. Revocation is
checked only where the operating system does so in its own verdict. Kernel TLS
is out of scope; [TLS-D6](./decisions.md#tls-d6-no-kernel-tls) says why.

[Section 1](#_1-the-contract-at-a-glance) gives the contract at a glance.
Section 2 specifies the engine, section 3 names and trust, section 4 the
configuration, section 5 the stream adapter, section 6 the mode for QUIC, and
section 7 the TLS libraries and platforms. [testing.md](./testing.md) names each
check and holds the evidence, [decisions.md](./decisions.md) records the
choices, and delivery is part of the [HTTP plan](../http/PLAN.md).

## 1. The contract at a glance

_Illustrative; the names are those of this page._

```d
auto trust = systemTrust();                       // probes the system's store once
auto config = TlsClientConfig.create(trust, alpn: ["h2", "http/1.1"]);
auto secure = connectTls(stream, config, "example.org");
if (secure.hasError)
    return report(secure.error);                  // kind, alert, reason text
assert(secure.value.alpn == "h2" || secure.value.alpn == "http/1.1");
```

1. **The engine performs no I/O, reads no clock of its own and never parks.**
2. **One step is indivisible.** Clearing the library's error state, the call
   and classifying its result happen with nothing in between.
3. **No client connection without a name to check.** There is no value that
   means "do not verify the name".
4. **Three endings are distinct:** the peer closed, the transport ended, the
   protocol failed.
5. **Errors are values with their text.** The reason is copied when it is
   classified, because the library's queue will be cleared by another fiber.
6. **Memory of the TLS library is separate.** This library's own memory per
   connection is fixed when the connection is created. What the TLS library uses
   is counted when the program asks for it.

## 2. The engine

```d
enum TlsStep { done, wantInput, wantOutput, wantVerdict, closed, truncated, failed }

struct TlsEngine // heap-pinned and move-only behind an owning handle
{
@safe nothrow @nogc:
    size_t feed(scope const(ubyte)[] cipher);    // bytes accepted
    void feedEnd();                              // the transport ended
    size_t drain(scope ubyte[] cipher);          // bytes to send, copied out
    size_t pendingOutput() const;                // how many there are
    ubyte[] beginReceive() return;               // or: room that a transport fills
    void endReceive(size_t n);
    const(ubyte)[] beginSend() return;           // or: bytes that a transport takes
    void endSend(size_t n);
    TlsStep handshake();
    TlsStep read(scope ubyte[] plain, out size_t n);
    TlsStep write(scope const(ubyte)[] plain, out size_t n);
    TlsStep write(scope const(ubyte)[][] segments, out size_t n); // as if they were one
    TlsStep close();
    size_t chainLength() const;                  // while wantVerdict: certificates sent
    size_t copyCertificate(size_t i, scope ubyte[] der) const; // 0 is the leaf; its size
    void supplyVerdict(TrustVerdict);            // answers wantVerdict
    size_t takeKeyLog(scope char[] lines);       // only when a key log is configured
    TlsSession takeSession();                    // one that a later connection may resume
    TlsError error() const;
}
```

<a id="tle1-no-io"></a>
**TLE1: No I/O.** No engine operation **may** issue a system call for I/O, park
the fiber, or invoke a delegate of the caller. Certificate verdicts that need
time are requested through the step `wantVerdict`
([TLV5](#tlv5-paused-verdict)).

<a id="tle2-indivisible"></a>
**TLE2: Indivisible step.** Each call into the TLS library **must** be preceded
by clearing the thread's error state and followed by classifying the result,
in one function that cannot park. An error left by other code on the thread
**must not** change the outcome of a step.

<a id="tle3-steps"></a>
**TLE3: Meaning of the steps.** `wantInput` means the operation continues when
more ciphertext has been fed. `wantOutput` means it continues when ciphertext
has been drained. Either can follow any operation. Neither is an error, and
repeating the operation without doing what was asked returns the same step.

<a id="tle4-borrowing"></a>
**TLE4: Borrowing.** Slices passed to an operation are borrowed for that call. A
`write` that returned `n > 0` has taken exactly those bytes. A `write` that
returned `n == 0` has taken none, and the caller **may** then repeat it, write
something else, or close. Once the TLS library has taken plaintext into a
record, the engine **must** report those bytes as accepted and finish the record
itself, before anything a later operation produces.

_Rationale:_ The TLS library expects an unfinished write to be repeated with the
same bytes. When a cancelled sender does not do that, OpenSSL reports the next
sender's bytes as sent and sends the old ones, and never sends the closing
alert. An engine that calls the library only when a whole record fits its output
avoids the state.

What `beginReceive` and `beginSend` lend **must** stay in place, and what
`beginSend` lends unchanged, until the matching call ends the loan. Meanwhile a
write or a close **may** run, and its output follows what is lent.

<a id="tle5-bounded-output"></a>
**TLE5: Bounded buffers.** In each direction the engine **must** hold at most
as much ciphertext outside the TLS library as the largest TLS record and an
alert take, and return `wantOutput` instead of growing.

<a id="tle6-endings"></a>
**TLE6: Endings.** After `feedEnd`, `read` **must** return the remaining
plaintext and then `closed` if the peer's `close_notify` was received, and
`truncated` otherwise. The library's option that treats the two alike **must
not** be set.

_Rationale:_ Only the protocol above knows whether a message was complete. An
HTTP response that ends with the connection is complete after `closed` and
damaged after `truncated`.

<a id="tle7-closing"></a>
**TLE7: Closing.** `close` **must** produce the `close_notify` alert once, after
all accepted plaintext, and not wait for the peer's. After `close`, `write`
takes nothing and returns `closed`, and `read` continues.

<a id="tle8-errors"></a>
**TLE8: Errors.** `failed` is terminal. `TlsError` **must** hold a kind, the
alert sent or received if any, and the library's reason text in a buffer of
its own, cut to 160 bytes. The kinds are: `handshake`, `untrusted`,
`wrongName`, `expired`, `noCommonProtocol`, `peerAlert`, `protocol`,
`configuration`, `outOfMemory`. No key, plaintext or certificate body is part
of an error.

<a id="tle9-post-handshake"></a>
**TLE9: After the handshake.** Renegotiation and post-handshake client
authentication **must** be refused. A key update from the peer **must** be
answered with the next write. A reader **must not** be made to wait for output
because of it.

<a id="tle10-memory"></a>
**TLE10: Memory.** After creation the engine's own code **must not** allocate.
This library **must not** install the TLS library's allocation hook, which is
one for the whole process and works only before its first use. A program **may**
call `installTlsMemoryCounter()` at its start, which fails when it is too late
as far as that can be known: AWS-LC does not tell when other code has already
used it, so the call belongs before any such use; `tlsMemory()` then reports the
current and the highest amount, and otherwise that it is unknown. Buffers of the
TLS library that an idle connection does not need **must** be released.

<a id="tle11-attributes"></a>
**TLE11: Attributes.** Every public operation is `@safe nothrow @nogc`.
Handles to keys, certificates and contexts are reference-counted by the TLS
library, and an owning handle here **must** keep every object alive that a
later call needs, whatever the order in which the caller drops them.

## 3. Names and trust

<a id="tlv1-name-required"></a>
**TLV1: A name is required.** Creating a client engine **must** take a
`PeerName`, and a `PeerName` is made only from a non-empty DNS name or from an
IP address. An empty name, a name with a leading dot, and a name with an
embedded NUL **must** fail before the TLS library sees them. One trailing dot
is removed.

<a id="tlv2-name-rules"></a>
**TLV2: Matching.** A DNS name **must** be matched against the certificate's
DNS alternative names only, with a wildcard standing for exactly one whole
leftmost label, per [RFC 9525](https://www.rfc-editor.org/rfc/rfc9525). An IP
address **must** be matched against the IP alternative names only. Whoever
decides about trust, the engine **must** match the name itself as well. The common
name is never used. A DNS name is sent as server name indication; an address
is not.

_Rationale:_ Android's trust manager takes the host name and does not match it
against the certificate. macOS and Windows match it, and doing it twice costs
nothing.

<a id="tlv3-system-trust"></a>
**TLV3: System trust.** `systemTrust()` **must** use:

| System  | Who decides                                                                                                                                                                         |
| ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Linux   | the TLS library, with the first readable source of: `SSL_CERT_FILE` and `SSL_CERT_DIR`, `NIX_SSL_CERT_FILE`, then the [known bundle paths](../../research/http/tls.md#trust-stores) |
| macOS   | the system's trust evaluation, given the peer's chain and name                                                                                                                      |
| Android | the platform's trust manager when the program has a Java virtual machine, otherwise the TLS library with the system's certificate directory                                         |
| Windows | the system's chain engine and its TLS server policy                                                                                                                                 |

The first source that can be read decides, also when it holds no certificate.
When none can be read or it holds none, `systemTrust()` **must** fail with an
error that names every path it tried, and **must not** return an empty trust. A certificate
directory **must** be read completely by `systemTrust()`, and never through the
TLS library's lookup by hash. `systemTrust()` blocks; the package of the stream
adapter offers a form that runs it on another thread.

_Rationale:_ That lookup opens files in the middle of a handshake, against
[TLE1](#tle1-no-io). It also depends on how the files are named, and Android
names them by a hash that OpenSSL no longer uses.

<a id="tlv4-other-trust"></a>
**TLV4: Other trust.** A caller **may** supply its own authorities, which
replace the system's. Accepting a certificate without a check is possible only
through a function whose name says so,
`TlsClientConfig.dangerouslyAcceptAnyCertificate`, and it **must** set a flag
that the connection reports.

<a id="tlv5-paused-verdict"></a>
**TLV5: Paused verdict.** When the operating system decides, the engine **must**
return `wantVerdict` with the peer's chain, and continue when the caller
supplies the verdict. The chain can be read until then. `copyCertificate`
returns the size of a certificate and copies it only when it fits. A step taken
without a verdict returns `wantVerdict` again and **must not** send anything or
accept the peer. A refusing verdict ends the handshake with the alert that fits
its reason. The stream adapter **must** ask the system on [threads that
can be abandoned](../event-horizon/networking.md#ehn21-system-resolver), never
on the loop's thread or on the pool that file operations share. There are at
most 8 of them, apart from those of name lookups; a verdict that finds none free
waits within its deadline. The job **must** own all that it uses: copies of the chain, the name
and the time. When the scope is cancelled or its
deadline passes, the handshake **must** fail at once, and the late verdict is
discarded.

_Rationale:_ On Windows the call may fetch intermediate certificates or
revocation lists from the network. The chain is copied and not lent, because
OpenSSL keeps certificates as objects and has no DER form to point at.

<a id="tlv6-time"></a>
**TLV6: Time.** Validity periods **must** be judged at a time the caller
supplies, by default the system clock at the start of the handshake. Android's
trust manager takes no time: with it, supplying another time than the default
**must** fail as a configuration error.

<a id="tlv7-resumption"></a>
**TLV7: Resumption.** A client session **must** be stored under a key made of
the peer name, the service (an argument of `connectTls`, the port of the origin
and not that of a proxy), the application protocols offered and the identity of
the configuration, and offered only for an equal key. The store is in memory,
belongs to one loop, holds at most 256 sessions, and uses each TLS 1.3 ticket
once. A connection that was closed without an error keeps its session usable.

## 4. Configuration

<a id="tlc1-floor"></a>
**TLC1: Versions.** TLS 1.2 is the lowest version. Compression and
renegotiation are off. Cipher and group choices are those of the TLS library.

<a id="tlc2-alpn"></a>
**TLC2: Application protocol.** A client offers a list and the connection
reports the protocol the server chose, or none. A server chooses its most
preferred protocol among those offered; without a common one it **must** end
the handshake with the alert `no_application_protocol`.

<a id="tlc3-server"></a>
**TLC3: Server credentials.** A server configuration holds one or more
certificate chains with keys, chosen by the requested name, the first being the
default. A key that does not match its certificate **must** fail at
configuration time. Replacing the configuration affects later handshakes only.

<a id="tlc4-client-certificate"></a>
**TLC4: Client certificate.** A client configuration **may** hold a
certificate chain and key, presented when the server asks. It is part of the
configuration's identity.

<a id="tlc5-keylog"></a>
**TLC5: Key log.** A key log exists only when the configuration asks for it in
code. The engine **must** keep the lines, at most 1 KiB of them, until
`takeKeyLog` takes them after a step, and the stream adapter passes them to the
caller's sink. No environment variable enables it.

<a id="tlc6-early-data"></a>
**TLC6: Early data.** Early data is off. The stream adapter does not offer it.
For QUIC it is enabled as [section 6](#_6-the-mode-for-quic) says.

## 5. The stream adapter

`TlsStream!(S, X)` wraps a byte stream `S` of `sparkles:event-horizon`, on fibers
of an executor `X`, and has the same operations: gathering send, receive, lent
receive, half-close, close. It is in a package of its own,
`sparkles:tls-event-horizon`, so that the engine does not depend on the loop.

<a id="tla1-same-operations"></a>
**TLA1: Same contract.** `TlsStream` **must** satisfy the stream requirements
[EHN5](../event-horizon/networking.md#ehn5-ownership),
[EHN10](../event-horizon/networking.md#ehn10-gathering-send) to
[EHN12](../event-horizon/networking.md#ehn12-stream-end) and
[EHN15](../event-horizon/networking.md#ehn15-lent-slice), with these differences.
The end of the stream is reported as either closed, which is zero bytes, or
truncated, which is the error `connectionReset` with `isTruncated` set.
`shutdownSend` sends an alert, so that it can park and is a point of
cancellation. `accepted` counts the bytes that were encrypted. When a send is
cancelled, what was encrypted and not yet sent **must** go first in the next one.

<a id="tla2-one-reader-one-writer"></a>
**TLA2: One reader, one writer.** One fiber may receive while another sends. A
step that needs the other direction **must** make progress without the other
fiber: ciphertext a read produces is sent by the reader, in order with the
writer's.

<a id="tla3-records"></a>
**TLA3: Records.** One gathering send **must** put its slices into as few
records as they need. Small slices are joined; a head and the start of its body
share a record. A record holds at most 16 KiB.

<a id="tla4-handshake"></a>
**TLA4: Handshake.** `connectTls` and `acceptTls` **must** return at the scope's
deadline or cancellation, also while a verdict is awaited, and free the engine
and close the stream on failure.

<a id="tla5-close"></a>
**TLA5: Close.** Closing an unfailed stream **must** try to send
`close_notify`, for at most 1 s, before the socket closes, also when the
caller's scope is cancelled. Dropping the value
without `close` closes the socket without it.

## 6. The mode for QUIC

<a id="tlq1-levels"></a>
**TLQ1: Levels.** `QuicTls` **must** take handshake bytes with their encryption
level, return handshake bytes with theirs, and hand out read and write secrets
as they become available, each exactly once and with the cipher suite it belongs
to. It performs no record layer, holds no packet number and knows no packet
format. TLE1, TLE2, TLE8 and TLE11 apply.

<a id="tlq2-parameters"></a>
**TLQ2: Transport parameters.** The local transport parameters are an opaque
byte string given before the handshake; the peer's are returned as soon as they
are authenticated, marked as such.

<a id="tlq3-early-data"></a>
**TLQ3: Early data.** A client **may** enable early data for a session whose
ticket allows it. The interface **must** hand out the early secret and, before
any 1-RTT data is delivered, say whether the server accepted. A server refuses
early data unless configured otherwise.

<a id="tlq4-packet-protection"></a>
**TLQ4: Packet protection.** For an engine that brings no cryptography of its
own, this library **must** provide the four operations of
[`isQuicCrypto`](../quic/SPEC.md#qcore1-pure) over the TLS library.

## 7. Libraries and platforms

<a id="tll1-one-binding"></a>
**TLL1: One interface, two libraries.** The library **must** build against
OpenSSL 3.5 and later and against AWS-LC from one source, chosen by a build
configuration, with the same public interface and the same result for every
check in [testing.md](./testing.md). OpenSSL is the default.

<a id="tll2-link"></a>
**TLL2: Linking.** On Linux and macOS the library comes from Nix or
`pkg-config`. On Android and Windows it is linked statically. A static program
**must not** rely on the certificate path compiled into the TLS library.

<a id="tll3-coexistence"></a>
**TLL3: Coexistence.** The library **must not** change process-wide state that
another user of the same TLS library in the process depends on: no global
cleanup, no replaced default context.
