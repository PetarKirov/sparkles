---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — HTTP/3

## Introduction

This page specifies the HTTP/3 engine of `sparkles:http`, for either role, and
when the client uses it. HTTP/3 is HTTP over [QUIC](../quic/SPEC.md). Its
advantage over HTTP/2 is that a lost packet delays only the streams whose bytes
it carried, and that a new connection is ready one round trip earlier. A client
that has met the server before can even send a request at once. Its cost is that
everything TCP and the kernel did is work of the program.

Much of HTTP/2 moves out of the way: QUIC owns streams, their numbers, flow
control and liveness. What remains is a thin engine for frames, field
compression and the rules of a message, which this page specifies against
[RFC 9114](https://www.rfc-editor.org/rfc/rfc9114) and
[RFC 9204](https://www.rfc-editor.org/rfc/rfc9204). The engine never sees a
packet, a socket or TLS; it talks to any QUIC connection that satisfies the
interface in [`sparkles:quic`](../quic/SPEC.md#_3-the-connection-interface), so
that it can be tested on scripted streams.

The client uses HTTP/3 only for the origins that its configuration names, and
can start TCP as well when QUIC is slow or fails. Learning from a response field
that a server offers HTTP/3 is off by default, and only its outline is given
here. Server push and priorities are left out as in HTTP/2, datagrams because
they serve other protocols, the dynamic compression table because it adds state
that can be attacked for a small gain, and HTTPS records in DNS because the
system's resolver does not return them. Section 1 covers the engine, section 2
choosing HTTP/3, section 3 early data. Checks are in
[testing.md](./testing.md#http-3).

## 1. The engine

<a id="h3e1-interface"></a>
**H3E1: One interface below.** The engine **must** use a QUIC connection only
through [`isQuicConnection`](../quic/SPEC.md#qc1-the-trait) and compile against
the scripted implementation in the tests and every real one.

<a id="h3e2-streams"></a>
**H3E2: Control streams.** The engine **must** open one control stream and send
its settings first; accept one control stream from the peer; treat a second one,
its closure, or a first frame other than `SETTINGS` as a connection error; and
abort reading of unidirectional streams of unknown type. It **must** accept the
two streams of the field compression, one of each at most; closing one, a second
one, and an insertion into the table of size 0 are connection errors.

<a id="h3e3-frames"></a>
**H3E3: Frames.** Order and placement of frames **must** follow RFC 9114 §7.2.
Unknown types are skipped without being stored and cost budget. The declared
length of a frame, up to 2<sup>62</sup>−1, **must not** cause an allocation. A stream
that ends inside a frame is an error.

<a id="h3e4-qpack"></a>
**H3E4: Field compression.** The engine **must** announce a dynamic table of
size 0 and no blocked streams, use only the static table when sending, and treat
a reference to the dynamic table as a decompression error. The Huffman code and
integers are those of [H2H1](./http2.md#h2h1-huffman) and
[H2H2](./http2.md#h2h2-integers), integers with a limit of 2<sup>62</sup>−1 and
nine continuation bytes.

_Rationale:_ Without a dynamic table there is no state shared between streams,
no blocking, and nothing to attack. The cost was measured at 45 bytes per small
response.

<a id="h3e5-messages"></a>
**H3E5: Messages.** [H2S3](./http2.md#h2s3-malformed), HM12, the limits HL1,
HL2, HL6, HL17 and HL19 and the budget **must** hold here too, with the codes of
HTTP/3. A decoded head beyond the limit fails its stream.

<a id="h3e6-send-until-acknowledged"></a>
**H3E6: Memory until acknowledged.** Body bytes that the program lends **must**
be released to it only when the peer has acknowledged them or the stream has
ended. A source that cannot lend for that long is copied into blocks of the
connection, within HL33.

<a id="h3e7-unprocessed"></a>
**H3E7: Unprocessed.** An exchange ended by `H3_REQUEST_REJECTED`, or whose
stream number is equal to or above the one in a `GOAWAY`, **must** be reported
with `processed = no`. (The number in HTTP/2 names the last stream that was
processed, the one in HTTP/3 the first that was not.)

<a id="h3e8-flow-control"></a>
**H3E8: Receiving.** The windows of [H2W1](./http2.md#h2w1-receive-window)
**must** hold for the streams of QUIC too. A stream's window is made larger by
[`grant`](../quic/SPEC.md#qc3-receiving) and given back by `consume`. The
connection's credit follows the program here: that stops no stream, because the
connection's window is the sum of all stream windows.

## 2. Choosing HTTP/3

<a id="h3u1-opt-in"></a>
**H3U1: Opt-in.** The client **must** use HTTP/3 only for origins for which its
configuration says so. With `h3First`, it starts a QUIC connection and, if that
is not ready within 250 ms or fails, connects by TCP as well; the first to be
ready serves the request. With `h3Only` there is no fallback.

<a id="h3u2-broken"></a>
**H3U2: Broken paths.** After QUIC failed for an origin while TCP worked, the
client **must** use TCP at once for that origin for 10 s, doubled at each
further failure up to 30 min and forgotten on success.

<a id="h3u3-alternatives"></a>
**H3U3: Alternatives (coarse).** Learning HTTP/3 from the `Alt-Svc` field is off
until enabled. An entry **must** be used only for the same host, be verified
against the certificate for the origin, be held in a bounded store in memory,
and be dropped on a 421. The remaining contract is written before the slice that
delivers it.

## 3. Early data

A client that has a session ticket can send a request in its first packet. That
request can be captured and sent again by an attacker, and the server may act on
it twice.

<a id="h3z1-explicit"></a>
**H3Z1: Explicit.** Early data **must** be off unless the client's configuration
allows it and the single request is marked with `earlyData = allow`. Only `GET`,
`HEAD` and `OPTIONS` without a body **may** be marked; another marked request is
an error of the caller.

<a id="h3z2-remembered"></a>
**H3Z2: What is remembered.** With the ticket the client **must** store the
transport parameters and HTTP/3 settings of the server, and use them for early
data. When the server accepts early data and then announces a lower value, the
connection is closed with the error the standards name.

<a id="h3z3-refused"></a>
**H3Z3: Refused.** When the server refuses early data, the client **must** send
the same request again on the same connection after the handshake, without
reporting anything to the caller but the attempt count. A response with status
425 to a request that was sent as early data **must** cause one repetition after
the handshake; to any other request it is returned.

<a id="h3z4-server"></a>
**H3Z4: Server.** The server **must** refuse early data.
