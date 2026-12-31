---
status: accepted
owner: sparkles:tls
reviewed: 2026-12-31
---

# `sparkles:tls` — Testing and evidence

## Introduction

The TLS library underneath is tested by its own project, so the checks here aim
at what this layer adds: the shape of the engine, the traps it removes, and the
decision whom to trust. All certificates are made in memory from a private
authority with short names and chosen dates, so no check needs a file, the
network or a wait.

The peers are independent of the engine: an engine built on the other TLS
library, and the `openssl s_client` and `s_server` programs. Two instances of
the same engine agree on their mistakes, so a check that uses only them counts
for the driver's behaviour and not for the protocol.

## 1. Checks

| Requirement | Check that falsifies it                                                                                                                                                                                                                                                                                                                       |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| TLE1        | the handshake and 4 MiB of data under a system-call trace filtered to the test thread show no I/O call, also with `SSL_CERT_DIR` set and with a key log                                                                                                                                                                                       |
| TLE2        | a foreign error is left in the thread's queue before every step of a full exchange; the outcome is unchanged                                                                                                                                                                                                                                  |
| TLE3, TLE4  | a full exchange with every split of the ciphertext up to 64 bytes, one byte at a time, and with output drained one byte at a time; every retried write comes from a new address; a write that took nothing is abandoned, then other bytes are written, or the connection closes: the peer receives exactly the accepted bytes, then the alert |
| TLE5        | 1 MiB written without draining: the engine's own memory does not change                                                                                                                                                                                                                                                                       |
| TLE6        | the three endings after the same data give `closed`, `truncated` and `failed`                                                                                                                                                                                                                                                                 |
| TLE7, TLE9  | the alert appears once; a key update request during a read-only phase, then a write; a renegotiation and a post-handshake certificate request from a scripted peer are refused                                                                                                                                                                |
| TLE8        | one case per kind; the text is unchanged after another engine failed; a sentinel in keys and plaintext appears in no error                                                                                                                                                                                                                    |
| TLE10       | the counting allocator sees no request of this library after creation; idle memory per connection is recorded for both libraries with the counter installed; installed after this library's first use, it fails and `tlsMemory()` is unknown                                                                                                  |
| TLE11       | contexts, keys and connections dropped in every order under AddressSanitizer                                                                                                                                                                                                                                                                  |
| TLV1, TLV2  | the table of [host name traps](../../research/http/tls.md#host-names): each trap's certificate and name, with the expected verdict from RFC 9525                                                                                                                                                                                              |
| TLV3        | per system: trusted authority and right name, wrong name, unknown authority, expired; an environment without any store lists the paths; a directory whose files have arbitrary names is trusted. On Android on the emulator, with and without a virtual machine                                                                               |
| TLV4        | only the dangerous constructor accepts a self-signed certificate, and the connection reports it                                                                                                                                                                                                                                               |
| TLV5        | a verdict function that blocks until released: other fibers on the loop and file operations run meanwhile; the handshake returns at its deadline, and the verdict that comes later has no effect under AddressSanitizer                                                                                                                       |
| TLV6        | the same chain is valid at one supplied time and expired at another                                                                                                                                                                                                                                                                           |
| TLV7        | a second connection resumes; it does not resume after changing the name, the port, the protocols, the trust or the client certificate; a ticket is offered once                                                                                                                                                                               |
| TLC1 to 6   | a peer limited to TLS 1.1 fails; protocol lists with and without a common entry; a mismatched key; a configuration replaced between two handshakes; an exported key-log variable has no effect                                                                                                                                                |
| TLA1 to 5   | the stream checks of [event-horizon](../event-horizon/networking.md#_10-verification) run on `TlsStream` over `SimNet` with every segment size from 1 to 17; a reader and a writer at once with key updates; record sizes read from the wire                                                                                                  |
| TLQ1 to 4   | handshakes driven through the interface against ngtcp2's own crypto helper; secrets compared with those of the peer; early data accepted, refused and with a changed ticket; TLQ4 against the vectors of RFC 9001's appendix                                                                                                                  |
| TLL1        | the whole suite runs for both libraries                                                                                                                                                                                                                                                                                                       |
| TLL2, TLL3  | a static program with a wrong compiled-in path connects; a second user of the library in the same process keeps working after the last connection closed                                                                                                                                                                                      |

The certificate corpus [x509-limbo](https://github.com/C2SP/x509-limbo) runs as
a scheduled job against each library with this layer's settings. Its failures
are the TLS library's, and are recorded, not fixed here.

## 2. Evidence ledger

The checks ran on Linux with OpenSSL 3.5.9 and AWS-LC 5.12.0, each with LDC,
with DMD and under AddressSanitizer. Where the operating system decides about
trust, the engine asks and waits as specified, but no system is connected yet.

| Requirement      | Status      | Evidence                                                                                                                                                                                                                                                 |
| ---------------- | ----------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| TLE1 to TLE5     | implemented | `TlsEngine`; tests `engine.io.none`, `engine.step.ignoresForeignErrors`, `engine.split.everySizeUpTo64`, `engine.split.tls12`, `engine.write.abandonedWriteLeavesNothing`                                                                                |
| TLE6, TLE7, TLE9 | implemented | tests `engine.read.threeEndings`, `engine.close.once`, `engine.keyUpdate.answeredWithTheNextWrite`, `engine.renegotiation.refused`, `engine.client.noAuthenticationLater`                                                                                |
| TLE8             | implemented | `TlsError`; tests `engine.error.kinds`, `engine.error.keepsItsText`; no test reaches `outOfMemory`                                                                                                                                                       |
| TLE10, TLE11     | implemented | `installTlsMemoryCounter`, `tlsMemory`; tests `engine.memory.idleConnections`, `engine.memory.tooLate`, `engine.ownership.droppedInEveryOrder`                                                                                                           |
| TLV1, TLV2       | implemented | `PeerName`; tests `name.PeerName.refused`, `engine.names.table`, `engine.names.commonNameIsNotUsed`, `engine.names.required`                                                                                                                             |
| TLV3             | in progress | Linux: `systemTrust`; tests `trust.system.places`, `trust.system.namesEveryPlace`. Android's directories are read and not tested; macOS, Windows and Android's trust manager are not connected                                                           |
| TLV4, TLV6       | implemented | `TlsTrust`; tests `engine.trust.dangerouslyAcceptAny`, `trust.fromPem`, `engine.trust.time`                                                                                                                                                              |
| TLV5             | in progress | the engine's part: test `engine.verdict.pause`; the threads come with the stream adapter                                                                                                                                                                 |
| TLV7             | implemented | `TlsSessionStore`; tests `engine.sessions.resume`, `engine.sessions.tls12`, `engine.sessions.noSecondVerdict`, `sessions.store.bounded`                                                                                                                  |
| TLC1 to TLC6     | implemented | `TlsClientConfig`, `TlsServerConfig`; tests `engine.error.kinds`, `engine.protocols.choice`, `engine.server.identities`, `config.credentials.refused`, `engine.client.certificate`, `engine.keyLog.onlyOnRequest`, `engine.keyLog.noEnvironmentVariable` |
| TLA1 to TLA5     | not started | —                                                                                                                                                                                                                                                        |
| TLQ1 to TLQ4     | not started | feasibility: [QUIC research](../../research/http/quic.md)                                                                                                                                                                                                |
| TLL1             | implemented | the configurations `unittest` and `unittest-aws-lc` of `libs/tls/dub.sdl` run the same tests                                                                                                                                                             |
| TLL2, TLL3       | not started | a static OpenSSL build for Windows was linked and ran under Wine; none exists for Android                                                                                                                                                                |
