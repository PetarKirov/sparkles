---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — HTTP/2

## Introduction

This page specifies the HTTP/2 part of `sparkles:http`. HTTP/2 carries many
exchanges over one connection. Each exchange is a stream of binary frames, its
header fields are compressed against a table that both sides update, and flow
control limits the body bytes that may be sent on each stream and on the whole
connection. One slow exchange no longer holds up the others, although a lost
packet still delays all of them. HTTP/2 also allows attacks in which small
frames cause much work or memory use: opening and cancelling streams, splitting
one header block into endless frames, a compressed field that expands thousands
of times, replies that pile up because the attacker does not read.

The [engine](./SPEC.md#_5-engines) for one connection is a state machine over
frames, for either role. Received bytes, commands on streams and the time go in;
events and frames come out. Three rules protect every part of it. Memory is
counted before it is taken. Each legal but useless frame, such as an empty one,
takes a token from a [misbehaviour
budget](../../glossary.md#misbehaviour-budget). On a server, a cancelled stream
still counts against the stream limit until its handler has returned.

The standards are [RFC 9113](https://www.rfc-editor.org/rfc/rfc9113) and, for
field compression, [RFC 7541](https://www.rfc-editor.org/rfc/rfc7541). They
define every frame and state; this page states what they leave open and what is
stricter here. Server push is left out because browsers no longer accept it,
priorities and the upgrade from HTTP/1.1 because RFC 9113 deprecates them, and
sharing a connection between origins because it blurs which server a credential
goes to. Section 1 covers frames, section 2 field compression, section 3
streams, section 4 flow control and output, and section 5 the budget. Checks are
in [testing.md](./testing.md#http-2).

## 1. Connections and frames

<a id="h2f1-start"></a>
**H2F1: Start.** The engine **must** send its preface and a `SETTINGS` frame
as its first output, and a client **may** send requests without waiting for the
server's settings. HTTP/2 is used when TLS negotiated `h2`, or when the program
configured it for a clear-text origin beforehand.

<a id="h2f2-settings"></a>
**H2F2: Our settings.** The engine **must** announce the limits it enforces:
header table size HL12, header list size HL1, stream window HL20, frame size
16,384, and on a server the streams of HL5. Until the peer has acknowledged the
settings, the standard's initial values hold for what it sends. When it has not
done so within 10 s, the engine **must** close the connection with
`SETTINGS_TIMEOUT`. A client **must** also announce that push is disabled; a
`PUSH_PROMISE` is then a connection error.

<a id="h2f3-peer-settings"></a>
**H2F3: The peer's settings.** A setting **must** take effect when it is
received, be acknowledged once, and be validated as RFC 9113 §6.5.2 demands. A
smaller header table takes effect at the next field block with the size update
of RFC 7541 §4.2, both when the size was lowered and raised in between. The
engine uses at most HL12 even if the peer offers more. A client **must** fail a
request whose head exceeds the list size that the peer announced, without
sending it.

<a id="h2f4-frame-checks"></a>
**H2F4: Frames.** The length of a frame **must** be checked when its 9-byte
header is complete, before any payload is stored. Padding that is as long as
the payload or longer, a frame on a stream of the wrong kind, and a frame of a
fixed size with another size are connection errors with the code the standard
names. Unknown frame types are skipped without being stored, and cost budget.

<a id="h2f5-continuation"></a>
**H2F5: Field blocks.** Between a `HEADERS` frame without `END_HEADERS` and its
last `CONTINUATION`, any other frame is a connection error. HL8 and HL9 bound
the block; exceeding either closes the connection with `ENHANCE_YOUR_CALM`.

<a id="h2f6-shutdown"></a>
**H2F6: Going away.** On the peer's `GOAWAY` the engine **must** refuse new
streams, let streams up to the given number finish, and end the others as
unprocessed. Requests that still wait for a stream go back to the [choice of a
connection](./client.md#hc15-checkout) with their place in the queue. No attempt
is counted for that, but a new connection made for them counts by
[HC19](./client.md#hc19-dead-dials). To close in order, a server **must** first
announce the highest possible stream number, then, after a round trip measured
with `PING` or after 1 s, whichever comes first, the last one it accepted.

## 2. Field compression

<a id="h2h1-huffman"></a>
**H2H1: Huffman code.** The decoder **must** refuse the end-of-string symbol,
padding of more than seven bits, and padding that is not all ones. The tables
are generated at compile time from the 257 code lengths of RFC 7541 appendix B.

<a id="h2h2-integers"></a>
**H2H2: Integers.** An integer above 2<sup>32</sup>−1, or one with more than five
continuation bytes, **must** be a compression error.

<a id="h2h3-table"></a>
**H2H3: Table.** The decoder's dynamic table **must** use one allocation, made
when the connection starts, whatever the peer sends. An entry larger than the
table empties it and is not an error. A size update above the announced size,
after the first field of a block, or beyond two per block, is an error.

<a id="h2h4-list-limit"></a>
**H2H4: Decoded size.** HL1 and HL2 **must** be checked before a field is copied
to the exchange's block, counting table entries as if they had been sent in
full. When a limit is exceeded the decoder **must** continue to the end of the
block to keep the table right, store nothing more, and fail only that stream,
which a server answers with 431.

_Rationale:_ One indexed field is one byte on the wire and up to 4 KiB in the
list. The expansion is bounded where it happens.

<a id="h2h5-errors"></a>
**H2H5: Errors.** Any decoding error **must** close the connection with
`COMPRESSION_ERROR`, because the tables of the two sides differ from then on.

<a id="h2h6-encoder"></a>
**H2H6: Encoder.** The encoder **must** use the static table and Huffman coding
where it is shorter, add nothing to the peer's dynamic table, and send sensitive
fields ([HM8](./messages.md#hm8-sensitive)) as never indexed. The output for a
list of fields therefore does not depend on earlier requests.

## 3. Streams

<a id="h2s1-states"></a>
**H2S1: States.** The states and transitions **must** be those of RFC 9113 §5.1
in one table that is data. A closed stream **must** keep no memory of its own. A
client knows from the highest number it used that every lower one of its own was
open, and drops late frames on them. A server keeps the numbers of the last 2 ×
HL5 streams it reset in a fixed ring; `HEADERS` or `DATA` on any other closed or
skipped number is a connection error.

<a id="h2s2-late-frames"></a>
**H2S2: Late frames.** Frames on a stream that this side reset **must** be
processed as far as the connection needs, then dropped: field blocks are
decoded, and the connection's credit for body bytes is given back at once. A
frame on a stream that was never opened is a connection error, `PRIORITY`
excepted.

<a id="h2s3-malformed"></a>
**H2S3: Malformed messages.** A stream **must** be reset with `PROTOCOL_ERROR`
when its head has: an upper-case name; a connection-specific field, or `te` with
another value than `trailers`; an unknown, repeated, missing or misplaced
pseudo-header; both an `:authority` and a different `host`; a field that fails
[HM3](./messages.md#hm3-valid-names) or [HM4](./messages.md#hm4-valid-values); a
`Content-Length` that is invalid by [HM11](./messages.md#hm11-content-length);
or a body that breaks [HM12](./messages.md#hm12-length-kept). A malformed
message **must not** reach the handler or the caller as a success.

<a id="h2s4-slots"></a>
**H2S4: Slots follow work.** On a server a stream **must** occupy one of its
HL5 slots until its handler has returned, even if the peer reset the stream
long before. A stream that finds no slot is refused with `REFUSED_STREAM`
before its request is handed on.

_Rationale:_ Opening and cancelling streams, or provoking the server to cancel
them, starts work without ever reaching a limit on open streams.

<a id="h2s5-numbers"></a>
**H2S5: Numbers.** A client **must** stop opening streams when the numbers run
out, or when the peer's limit is reached. The connection then counts as full,
not as broken.

<a id="h2s6-end-without-body"></a>
**H2S6: Early complete response.** When a server ends its response before it
received the whole request, the client **must** deliver the response, and stop
sending when the server resets the stream with `NO_ERROR`. That reset does not
fail the exchange.

<a id="h2s7-unprocessed-streams"></a>
**H2S7: Unprocessed streams.** An exchange that ended by `REFUSED_STREAM`, or
whose number is above the last one in a `GOAWAY`, **must** be reported with
`processed = no`. So is one that ended by `HTTP_1_1_REQUIRED`, which the client
**must** repeat over HTTP/1.1, and remember for the origin.

## 4. Flow control and output

<a id="h2w1-receive-window"></a>
**H2W1: Receiving.** A stream whose program has read what arrived **must** have
at least half of HL20 as its window. A stream gets a larger window, up to HL29,
while the sum of what all streams have beyond HL20 stays within HL29: on a
client when the request is sent, on a server when the handler first reads the
body, and otherwise as soon as another stream gives its part back. Credit for a
stream is given back when the program has consumed the bytes, in steps of half
its window; padding counts as consumed when it arrives. The connection's window
is 64 KiB larger than the largest possible sum of all stream windows, and its
credit is given back, for bytes that arrived, whenever 32 KiB are due, so that
it never stops a stream that has credit of its own. While HL20 is below 65,535
and the peer has not acknowledged our settings, the connection's window **must**
stay at its initial 65,535 bytes and its credit follow the program. Unread bytes
of a stream are stored joined, so that a small frame costs no more memory than
its bytes. Dropping or resetting a stream frees its unread bytes and its part of
HL29. Memory is taken when bytes arrive, not when a stream opens. A peer that
sends more than its credit breaks the protocol.

_Rationale:_ Unread bytes are bounded by HL5 × HL20 + HL29 per connection, or by
65,535 if that is more, and a body that nobody reads holds up no other stream.
If the connection's credit waited for the program instead, a few parked bodies
would stop the whole connection.

<a id="h2w2-send-window"></a>
**H2W2: Sending.** The engine **must** send body bytes only within both windows,
accept a window that a change of settings made negative, and treat an increment
of zero or an overflow beyond 2<sup>31</sup>−1 as the error the standard names.
An empty `DATA` frame that ends the stream needs no credit. HL7 bounds how long
a stream waits.

<a id="h2w3-fair-output"></a>
**H2W3: Fair output.** Streams with data to send **must** take turns, one frame
at a time. Control frames go first. A `HEADERS` frame and its continuations are
never interrupted.

<a id="h2w4-borrowed-bodies"></a>
**H2W4: Bodies stay with the program.** Body bytes **must** be sent from the
program's memory as a slice behind a frame header that the engine owns. The
engine says when a slice is no longer needed. When an exchange is cancelled
after part of a frame was sent, the engine **must** copy the unsent rest of that
frame, at most 16,384 bytes, to memory reserved for this. The driver first ends
a send that is under way and reports how much was accepted; then the slice is
free.

<a id="h2w5-reserved-replies"></a>
**H2W5: Reserved replies.** A reset or a window update **must** be kept in the
state of its stream, at most one of each, updates being added up. Replies that
belong to no stream (acknowledgements of `PING` and `SETTINGS`, and resets of
streams without state) **must** have reserved memory for HL10 entries. When that
is used up because the peer does not read, the connection closes. The engine
**must not** wait for the peer to read in order to answer it.

<a id="h2w6-ping"></a>
**H2W6: Liveness.** A client **must** send a `PING` on a connection with
exchanges in progress from which nothing was received for 15 s, and fail the
connection when nothing arrives within another 15 s. It sends none on an idle
connection.

## 5. The misbehaviour budget

<a id="h2b1-costs"></a>
**H2B1: Costs.** A connection starts with HL6 tokens. Each of these events
**must** cost one:

- a stream that the peer resets before the response head was sent (on a client:
  received), or that this side resets because the peer broke a rule;
- a stream refused for lack of a slot, except the first HL5 before the peer has
  acknowledged our settings, and except one for each stream that the peer cancelled and
  that still holds its slot;
- an empty `DATA` frame without the end flag;
- a `PRIORITY` frame beyond 100 and four for each stream opened;
- a `SETTINGS` frame after the first, and an acknowledgement that was not due;
- a `PING` that arrives before the reply to an earlier one was sent;
- a `WINDOW_UPDATE` for a closed stream or of fewer than 64 bytes, beyond 100 and one
  for each KiB of body sent on the connection;
- any other frame that advances no exchange and is not an error, such as an empty
  `CONTINUATION`, a third `GOAWAY`, or an unknown type.

These cost nothing: a stream that the program cancelled; a reset with `NO_ERROR`
after a complete response; a refusal that [HC22](./client.md#hc22-unprocessed)
does not count; and, on a stream that this side reset, one field block and
`DATA` within the credit that the stream had. Anything more on such a stream
costs one per frame.

_Rationale:_ Small `DATA` frames are free because servers send small events, and
because they cost the sender as much as they cost the reader. Go's client
returns credit in steps of 4 KiB, also for streams that have ended.

<a id="h2b2-refill"></a>
**H2B2: Refill.** An exchange that completes in order **must** return one token,
up to the initial number. Time returns none.

<a id="h2b3-empty"></a>
**H2B3: Empty.** At zero the engine **must** send `GOAWAY` with
`ENHANCE_YOUR_CALM` and close. The reason, with the event that cost most, is
reported once to the connection's observer.
