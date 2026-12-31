---
status: accepted
owner: sparkles:quic
reviewed: 2026-12-31
---

# `sparkles:quic` — Specification

## Abstract

`sparkles:quic` gives Sparkles programs QUIC connections: encrypted, multiplexed streams
over UDP. It defines the client's side of a QUIC connection as an interface that contains no
packets and no sockets. Behind it stands a protocol engine: an established library, or one
written in D that is tested against it. A separate driver moves packets between an engine
and the event loop.

## Introduction

QUIC does inside the program what the kernel does for TCP: acknowledgement, loss recovery,
congestion control, flow control and connection setup, all inside encrypted UDP packets.
[HTTP/3](../http/http3.md) needs it. The protocol is specified in RFC 9000, 9001 and 9002,
and mature implementations took years to write.

A project that waits for its own engine has no HTTP/3 for a long time, and one that binds
a library directly to its HTTP code can never replace it. The
[research](../../research/http/quic.md) compares the alternatives.

The approach is one interface with replaceable implementations. It speaks of streams,
flow-control credit, acknowledgement and closing. Packets are the business of a [protocol
engine](../../glossary.md#protocol-engine) and its driver. The first implementation wraps
[ngtcp2](https://github.com/ngtcp2/ngtcp2). The second is an engine in D that reuses the
packet and frame codecs of this package and is tested against the first. The interface also
leaves room for a QUIC socket of the Linux kernel, which is not an engine because the kernel
does the I/O; it is out of scope until a released kernel has one that works.

This page defines the interface, which HTTP/3 depends on, and the rules for every engine. It
leaves out the internals of the D engine (recovery, congestion control, key updates and
connection identifiers), because nothing above the interface depends on them. It covers the
connecting side only: the listening side, with many connections on one socket, is another
problem, with [a slice of its own](../http/PLAN.md#s11-http-3-in-the-server). Migration to
another path, version 2, multipath and unreliable datagrams are out of scope, because HTTP/3
needs none of them.

Section 1 gives the contract at a glance, section 2 the packages, section 3 the interface,
section 4 the rules for engines, section 5 the driver. Section 6 names the checks and
evidence, section 7 the decisions. Delivery is in the [HTTP plan](../http/PLAN.md).

## 1. The contract at a glance

1. **The interface has no packets in it.** What a consumer sees is streams and the state
   of the connection.
2. **An engine does no I/O and reads no clock.** The driver does both.
3. **Received bytes are lent and credit follows consumption.** A consumer that does not
   read holds the peer back.
4. **Sent bytes are needed until acknowledged,** not until sent.
5. **A full send queue is not an error,** and a lost send is a lost packet.
6. **Codecs link nothing.** Reading and writing packets needs no cryptography library.

## 2. Packages

| Package                       | Holds                                                                     | Depends on                                |
| ----------------------------- | ------------------------------------------------------------------------- | ----------------------------------------- |
| `sparkles:quic`               | the interface, its scripted test implementation, the codecs, the D engine | `sparkles:base`                           |
| `sparkles:quic-ngtcp2`        | the interface over ngtcp2                                                 | `sparkles:quic`, `sparkles:tls`, ngtcp2   |
| `sparkles:quic-event-horizon` | the driver                                                                | `sparkles:quic`, `sparkles:event-horizon` |

<a id="qcore1-pure"></a>
**QCORE1: Pure core.** `sparkles:quic` **must** build and pass its tests without the event
loop, a TLS library or ngtcp2. The TLS handshake is supplied through the interface of
[TLQ1](../tls/SPEC.md#tlq1-levels), stated as a trait. Packet protection is supplied through
another, `isQuicCrypto`: seal, open, compute a header mask, and derive a key from a secret,
each for a given cipher suite.

## 3. The connection interface

```d
enum isQuicConnection(C) = /* the operations below compile */;

// Streams, for the consumer
IoResult!StreamId open(Direction);              // or: no credit
Peeked peek(StreamId) return;                   // next bytes in order; may be empty
void consume(StreamId, size_t n);               // gives credit back
void grant(StreamId, size_t n);                 // makes the stream's window larger
StreamResult!Written write(StreamId, scope const(ubyte)[] bytes, bool fin); // copied
StreamResult!bool lend(StreamId, ref SendBlock block, bool fin); // kept until acknowledged
void reset(StreamId, ulong code);
void stopSending(StreamId, ulong code);
void close(ulong code, scope const(char)[] reason);
bool nextEvent(out QuicEvent event);

struct Peeked { const(ubyte)[] bytes; bool fin; }  // fin: nothing follows these bytes
struct Written { size_t bytes; bool fin; }         // what was taken
enum StreamError { stopped, reset, closed }        // the error of a StreamResult
```

<a id="qc1-the-trait"></a>
**QC1: The trait.** `isQuicConnection` **must** require exactly the operations above and the
state queries for the handshake, early data, the negotiated protocol, the peer's limits, the
error that ended the connection, and the resumption state: an opaque value that holds what a
later connection must remember for early data, and that is given to it at its creation. A
consumer **must not** use anything else of an engine.

<a id="qc2-stream-numbers"></a>
**QC2: Numbers.** Stream numbers and error codes are 64-bit values of at most
2<sup>62</sup>−1. The class of a stream (who opened it, one or two directions) is part of
its number.

<a id="qc3-receiving"></a>
**QC3: Receiving.** `peek` **must** return bytes in stream order, valid until the next
`consume` or `stopSending` of that stream; received packets, other streams and a reset by
the peer do not end the slice. `fin` **must** be true exactly when the peer ended the stream
in order and no byte follows those returned. Only `consume` returns credit to the peer, for
the stream and the connection, and only `grant` adds to a stream's window. The initial
windows and the number of streams are given when the connection is created. The bytes an
engine holds unread **must not** exceed the credit it gave.

<a id="qc4-sending"></a>
**QC4: Sending.** `write` **must** copy as much as the stream's buffer of 256 KiB and the
flow control allow and return that amount, and whether the end was taken too. On a stream
that the peer stopped or that has ended it **must** return the error. `lend` moves from the
block only when it returns true; when the queue is full it returns false and the caller
keeps the block. An event **must** return it when all of it was acknowledged or the stream
ended. The memory of a lent block is not read afterwards.

<a id="qc5-events"></a>
**QC5: Events.** Events report: handshake complete, early data accepted or refused, a stream
opened by the peer, a stream readable or writable, the end of its receiving side, a reset or
stop with its code, a returned block, more stream credit, and the end of the connection with
its cause. For a stream they arrive in the order in which they happened. The queue is
bounded: while it is full the engine takes no further packet. When early data was refused,
every early stream **must** end and every lent block be returned before the event that says
so.

<a id="qc6-end"></a>
**QC6: End.** The cause of the end **must** be one of: closed by us, closed by the peer with
a transport or an application code, idle timeout, handshake failure with its
[TLS error](../tls/SPEC.md#tle8-errors), version not supported, or stateless reset.

## 4. Rules for engines

An engine has a second face for its driver: `receive` a datagram, `poll` for datagrams to
send, `nextDeadline`, `onTimeout`, and the report of a datagram that was too large. A kernel
implementation does not have it.

<a id="qcore2-effects"></a>
**QCORE2: Explicit effects.** An engine **must** change state only through its operations,
which take the time and, where needed, randomness as arguments. It performs no I/O, reads
no clock, allocates only from the pool it was given and calls nobody back.

<a id="qcore4-checked"></a>
**QCORE4: Checked input.** A packet that is malformed or fails authentication **must** be
dropped or end the connection as RFC 9000 prescribes, and never cause an assertion failure.
Nothing in a packet is acted on before it is authenticated, except where the RFC says so.

<a id="qcore5-budgets"></a>
**QCORE5: Budgets.** The bytes, records and streams an engine keeps, and the work of one
call, **must** be bounded by its configuration. This includes ranges of received packets,
gaps in stream data, handshake bytes out of order, connection identifiers and paths under
validation.

<a id="qtime1-time"></a>
**QTIME1: Time.** Instants are monotonic. An instant before the last one counts as that last
one. A deadline is due when `now >= deadline`. Arithmetic on instants **must** saturate.

<a id="qout1-transmit"></a>
**QOUT1: Transmit.** `poll` **must** write whole datagrams into the caller's buffer, all of
equal size but the last, and count them as sent. A datagram that the driver could not send
is treated as lost by the network; the driver reports only that a size was too large. A
datagram is never sent in part.

<a id="qcore6-anti-amplification"></a>
**QCORE6: Limits on sending.** An engine **must** respect the congestion window, the
anti-amplification limit and the pacing of RFC 9002 and 9000 §8.1. At most ten datagrams are
handed out for one send unless the configuration allows more.

## 5. The driver

<a id="qe1-ingress"></a>
**QE1: Incoming.** The driver **must** pass only complete datagrams with their address, ECN
mark and exact length to the engine ([EHN32](../event-horizon/networking.md#ehn32-complete-datagrams)).
An empty datagram is not the end of anything.

<a id="qe2-loop"></a>
**QE2: One wake-up.** At each wake-up the driver **must** take what has arrived, at most 64
datagrams, let the consumer handle events, send until `poll` has nothing, and arm the timer
for `nextDeadline`. A timer that was replaced has no effect. An operation of the consumer
that gives credit, writes or closes **must** wake the driver in the same turn of the loop.

<a id="qe3-ownership"></a>
**QE3: Ownership.** Sockets, buffers and the engine **must** stay alive until every operation
that refers to them has completed, on cancellation too.

<a id="qe4-socket"></a>
**QE4: Sockets.** A client connection uses one connected socket of its own.

<a id="qe5-close"></a>
**QE5: Closing.** Closing **must** send the closing packet once, and answer packets that
still arrive as RFC 9000 §10.2 allows, for at most three probe timeouts, without delaying
the caller. The driver therefore belongs to a scope that outlives the caller's, that of the
client; when that scope ends, it stops at once.

## 6. Verification

The scripted implementation of the interface lets HTTP/3 be tested without any engine. An
engine is tested in one process against another engine over a
[simulated link](../event-horizon/networking.md#ehn43-datagram-link) in virtual time. The
oracle for the D engine is ngtcp2, which shares no code with it; the oracle for the wrapper
are the programs of other projects: the HTTP/3 servers of nginx, Caddy and H2O.

| Requirement            | Check that falsifies it                                                                                                                                                                                                                                                                                                                                                                     | Status      | Evidence                                                          |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- | ----------------------------------------------------------------- |
| QCORE1                 | the package's tests run in an environment without those libraries                                                                                                                                                                                                                                                                                                                           | not started | —                                                                 |
| QC1, QC2               | one consumer test compiled for every implementation                                                                                                                                                                                                                                                                                                                                         | not started | —                                                                 |
| QC3 to QC6             | contract tests run against every implementation: unread data stops the peer at the window; a stream that ends with, after and without data; an end that does not fit; a write on a stopped stream; a slice read again after 100 further packets; refused early data returns its blocks; a lent block is overwritten after its return and the peer still receives the original under 5% loss | not started | wrapper tried in the [QUIC research](../../research/http/quic.md) |
| QCORE2, QTIME1         | the same script gives the same bytes twice; time that goes backwards; deadlines at the ends of the range                                                                                                                                                                                                                                                                                    | not started | —                                                                 |
| QCORE4, QCORE5, QCORE6 | the [attack table](../../research/http/quic.md) row by row with a scripted peer; memory at its bound; mutated packets                                                                                                                                                                                                                                                                       | not started | —                                                                 |
| QOUT1, QE1 to QE5      | the simulated link with loss, reordering and a full socket; loopback with injected errors; cancellation at every suspension point                                                                                                                                                                                                                                                           | not started | —                                                                 |

Codecs for integers, packet headers and three frame types exist on an unmerged branch with
their own contracts and 71 tests. They join this tree with their pages (varint, headers,
frames, acknowledgements) and keep the identifiers those pages use. Until then they are not
evidence.

## 7. Decisions

**QD1: Pure core and separate driver (accepted).** The split keeps a dependency out of every
user of the codecs, and makes engines testable in virtual time.

**QD3: ngtcp2 first, a D engine second (accepted).** ngtcp2 is C, takes time as an argument,
does no I/O, and works with both TLS libraries. As the first engine it lets HTTP/3 be
finished and measured. When the D engine has replaced it, it stays as the oracle in tests.
**Cost:** a binding that is later used only for tests.

**QD4: Room for the kernel (accepted).** The interface has no packets because a kernel
implementation has none. In the sources of Linux 7.4 the protocol number is
reserved and its socket calls return "not supported". **Revisit** with Linux 7.5.

**QD5: Copy small, lend large (accepted).** Encryption reads the plaintext and writes the
datagram, so a copy of a request head costs little, while a large body must stay somewhere
for a round trip.
