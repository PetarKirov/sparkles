---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — HTTP/1.1

## Introduction

This page specifies how `sparkles:http` reads and writes HTTP/1.1. HTTP/1.1 is
text, and its danger is that text can be read in two ways. The standard permits
a recipient many small tolerances, and each of them has been the difference
between two implementations that an attacker used. This page fixes one answer
for each, and reads requests more strictly than responses. If a server
misjudges where a request ends, it takes the remaining bytes for another
request, and an attacker can use that. A client expects one response and closes
the connection when in doubt.

The [engine](./SPEC.md#_5-engines) for one connection handles one exchange at a
time. It is a cycle: idle, a request, a response, idle again. The program pulls
one event per call, and body data is a [lent
slice](../../glossary.md#lent-slice) of the received bytes. The standard is
[RFC 9112](https://www.rfc-editor.org/rfc/rfc9112); where the table in section
1 is stricter than it, the [research](../../research/http/http1-parsing.md) has
the survey of what others do.

The client never sends a second request before the first answer is complete
(pipelining), because one slow or failed answer would then decide the fate of
all behind it, and HTTP/2 solves that better. A server that receives such
requests handles them one after the other. Section 1 covers parsing, section 2
chunked bodies, section 3 writing, section 4 the life of a connection. Checks
are in [testing.md](./testing.md#http-1-1).

## 1. Parsing a head

<a id="h1p1-head-copy"></a>
**H1P1: The head is copied, once.** The engine **must** copy the bytes of a
head into the exchange's block as they arrive, remember how far it looked for
the end, and parse when the head is complete. It never asks the caller to keep
part of a head. Fields refer to that block.

<a id="h1p2-decisions"></a>
**H1P2: Decisions.** The parser **must** follow this table. "Server" is the
column for requests, "client" the one for responses.

| Row | Input                                                                                                        | Server                                                | Client                               |
| --- | ------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------- | ------------------------------------ |
| P1  | Empty lines before the start-line                                                                            | skip up to four CRLF                                  | none: see [H1C4](#h1c4-idle-watch)   |
| P2  | A line of the head ends with LF without CR                                                                   | refuse, 400                                           | accept                               |
| P3  | CR not followed by LF                                                                                        | refuse, 400                                           | refuse                               |
| P4  | Space or tab at the start of the first field line                                                            | refuse, 400                                           | refuse                               |
| P5  | Space or tab between field name and colon                                                                    | refuse, 400                                           | refuse                               |
| P6  | A field continued on the next line                                                                           | refuse, 400                                           | join the parts with one space        |
| P7  | A name that is not a `token`, or is empty                                                                    | refuse, 400                                           | refuse                               |
| P8  | A control byte other than tab in a value                                                                     | refuse, 400                                           | refuse                               |
| P9  | A target outside [HM9](./messages.md#hm9-targets)                                                            | refuse, 400                                           | —                                    |
| P10 | Version `HTTP/1.` and one digit                                                                              | 0 is 1.0, any other is 1.1                            | same                                 |
| P11 | Any other version                                                                                            | refuse, 505; 400 if it is not `HTTP/` digit `.` digit | refuse                               |
| P12 | More than one space between parts of the start-line; behind the status code the second belongs to the reason | refuse, 400                                           | refuse, but accept before the reason |
| P13 | No space and no reason after the status code                                                                 | —                                                     | accept                               |
| P14 | `Host` missing in 1.1, repeated, or not a host by [HU2](./messages.md#hu2-host) with an optional port        | refuse, 400                                           | —                                    |
| P15 | A status that is not three digits, or below 100                                                              | —                                                     | refuse                               |

_Rationale:_ Row P2 is accepted in responses because no later reader interprets
the message again; that argument fails for requests and for the framing of
chunks.

<a id="h1p3-limits"></a>
**H1P3: Limits.** HL1 to HL3 **must** be checked while the bytes arrive. A
request line that alone exceeds HL1 gets 414, any other head 431. On HTTP/1.1 the
bytes that HL1 counts are those received, line ends and blanks included.

<a id="h1p4-events"></a>
**H1P4: Events.** For one message the engine **must** report, in this order:
one head, any number of data events, trailers if there are any, and one end.
Interim responses (100 to 199, except 101) are reported as heads of their own
kind before the final head. Status 101 is an error unless the request
[offered an upgrade](#h1u1-offer), and then it ends the messages of the
connection.

## 2. Chunked bodies

<a id="h1b1-chunk-line"></a>
**H1B1: Chunk lines.** A chunk size **must** be one to sixteen hexadecimal
digits with a value of at most 2<sup>63</sup>−1. The line **must** end with
CRLF, on the client too. Spaces and tabs between the size and a semicolon are
skipped; between the size and the CRLF the client skips them and the server
refuses. Text after a semicolon is skipped and not reported; it **must not**
contain a control byte other than tab. HL15 and HL16 bound it.

<a id="h1b2-chunk-end"></a>
**H1B2: End of the data.** The two bytes after the data of a chunk **must** be
compared with CRLF, and anything else refused.

<a id="h1b3-early-end"></a>
**H1B3: Early end.** When the transport ends before the length of a body is
reached or before the last chunk and its trailers, the engine **must** report
`truncated`. For a body that lasts until the connection closes, it **must**
report the end only if the transport ended in order, which over TLS means with
the peer's closing alert ([TLE6](../tls/SPEC.md#tle6-endings)).

## 3. Writing

<a id="h1s1-canonical"></a>
**H1S1: Canonical form.** The writer **must** produce only the form that the
strictest reader accepts: single spaces, CRLF, no empty lines, no folding,
decimal lengths without leading zeros, chunks without extensions.

<a id="h1s2-framing-fields"></a>
**H1S2: Framing fields.** To a message with a body the writer **must** add
exactly one framing field: `Content-Length` when the length is known,
`Transfer-Encoding: chunked` when it is not. A request without a body gets
none, except `POST`, `PUT` and `PATCH`, which get `Content-Length: 0`; a
response without one gets that too, except as [H1S5](#h1s5-no-body-response)
says. To an HTTP/1.0 client the server sends an unknown length by closing the
connection.

<a id="h1s3-host-first"></a>
**H1S3: `Host`.** The client **must** send `Host` as the first field, from the
[origin](./messages.md#hu3-origin), without the port when it is the default.

<a id="h1s4-one-send"></a>
**H1S4: Head and body together.** The head and the first piece of the body
**must** be available as output together when both exist, so that one send
carries them.

<a id="h1s5-no-body-response"></a>
**H1S5: Responses without a body.** For a response to `HEAD` and for status 204
and 304 the server **must** send no body byte, whatever the handler wrote.
Status 1xx and 204 get no framing field. An answer to `HEAD` and a 304 get a
`Content-Length` only when the handler declared the length that the `GET` would
have.

## 4. The connection

<a id="h1c1-states"></a>
**H1C1: States.** Each side of an exchange is in one of these states: `idle`,
`head`, `body`, `done`, `mustClose`, `closed`, `failed`. One table **must**
define every transition for every pair of state and event, for both sides, and
the pairs without a transition are errors. The table is data that the tests
enumerate.

<a id="h1c2-reuse"></a>
**H1C2: Reuse.** A connection returns to `idle` only when: both sides are
`done`; the message version was 1.1; neither side sent `Connection: close`; the
response did not end with the connection; [row 6 of
HM10](./messages.md#hm10-one-function) did not apply; and, on the client, no
received byte is left. In every other case it **must** be closed.

<a id="h1c3-pipelining"></a>
**H1C3: Early requests.** Bytes that a server receives behind a complete
request **must** stay unread until the response is complete. The engine then
reports `paused` and consumes no more input. The driver goes on receiving, up
to HL32, so that it notices when the client is
[gone](./server.md#hv10-cancellation).

<a id="h1c4-idle-watch"></a>
**H1C4: Idle connections.** On an idle client connection the engine **must**
treat any received byte, and the end of the transport, as the end of the
connection. CR and LF are no exception. A byte that arrives after a request was
handed over, and before any part of it was sent, answers nothing either, and
**must** fail the exchange as not processed.

<a id="h1c5-early-response"></a>
**H1C5: Early response.** When a final response arrives while the client is
still sending a body, the client **must** deliver the response. If its status
is 300 or higher, it **must** stop sending the body and mark the connection as
not reusable. Otherwise sending continues while the response is read
([HC3](./client.md#hc3-send)). Once a response is complete, a stall or failure
of the rest of the upload **must not** fail the exchange; the connection is
then closed.

<a id="h1c6-expect"></a>
**H1C6: `Expect: 100-continue`.** The client sends it only when asked to. It
then **must** wait for an interim or final response, at most 1 s, before the
body. A server **must** send `100 Continue` when the handler first asks for the
body, and not send it when the handler answers without asking. Such an answer
**must** carry `Connection: close`, because the client may or may not send the
body and the server cannot tell which. A client that speaks HTTP/1.0 gets no
interim response. On HTTP/2 and HTTP/3 the interim response is sent likewise,
and an answer without it ends the stream by [HV7](./server.md#hv7-body).

<a id="h1c7-closing"></a>
**H1C7: Refusals.** After a server refused a request, it **must** send the
response, end its sending direction, and read and discard input for at most the
time and size of HL22 before it closes.

_Rationale:_ Closing with unread input makes the system send a reset, and the
client may then lose the response that explains the refusal.

## 5. Handing the connection over

Another protocol can begin as an HTTP/1.1 request and then keep the connection
([RFC 9110 §7.8](https://www.rfc-editor.org/rfc/rfc9110#section-7.8)). WebSocket
does. The engine carries the request and the answer, and gives up the connection
at the exact byte at which the other protocol starts.

<a id="h1u1-offer"></a>
**H1U1: Offer.** Only the operation for upgrades **may** create an offer. The
request **must** be a `GET` without a body, over HTTP/1.1, and name exactly one
protocol in `Upgrade`, with `Connection: Upgrade`.

<a id="h1u2-acceptance"></a>
**H1U2: Acceptance by the client.** A 101 **must** count as acceptance only when
it has the option `upgrade` in `Connection` and names the offered protocol, and
no other, in `Upgrade`, compared without regard to case. Any other 101 is a
framing error. A final response of another status is an ordinary response, and
the connection continues as after any request.

<a id="h1u3-server"></a>
**H1U3: Acceptance by the server.** The engine **must** report an offer together
with the request's head, and accept only when told to. It **must not** report one
from a request that has a body, is not a `GET`, came over HTTP/1.0, or names
`Upgrade` without the option in `Connection`; such a request is answered as if it
had no offer. After accepting, it sends the 101 and nothing else.

<a id="h1u4-exact-end"></a>
**H1U4: The exact end.** After acceptance the state is `handedOver` for both
sides. The engine **must not** consume a byte behind the empty line of the 101 or
of the accepted request, and refuses every later command. The bytes that were
received behind it belong to the other protocol, and the driver gives them to it
before anything it receives later.

_Rationale:_ A server may send its first WebSocket frame in the same segment as
the 101. A byte lost or read twice there shifts every later frame.
