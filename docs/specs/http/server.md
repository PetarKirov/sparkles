---
status: accepted
owner: sparkles:http-event-horizon
reviewed: 2026-12-31
---

# `sparkles:http-event-horizon` — The server

## Introduction

A server accepts connections from anybody. Its author thinks about one request and
its answer; the server has to think about ten thousand connections that send
nothing, a client that never reads, and a shutdown in the middle of a download.
This page specifies the origin server of `sparkles:http-event-horizon`, for
programs such as a development tool that serves a directory, a small service, or a
test peer for the client.

A handler is ordinary code on a fiber. It reads the request, reads the body if it
wants to, and writes a response. Everything it starts belongs to the scope of its
request, so that when the client goes away the handler is cancelled, and when the
handler has returned, everything it started has ended. Around the handlers, the
number of connections is limited, deadlines close those that are silent or do not
read, and a shutdown lets running requests finish until a time limit. Routing,
sessions, templates and middleware are not part of this library: a handler is one
function, and composing functions is the program's business.

Clients reach the server directly or through a proxy. The server is never a proxy:
it forwards no request. Section 1 covers connections, section 2 requests and
responses, section 3 shutdown and observation. [Serving files](./files.md) is a
handler of its own. Checks are in [testing.md](./testing.md#server).

## 1. Connections

<a id="hv1-serve"></a>
**HV1: Serving.** `serve(scope, listeners, config, handler)` **must** accept on
every listener, run each connection as a child of the scope, and return when the
scope ends or [shutdown](#hv13-shutdown) has finished. A failure in one
connection or handler **must not** end another.

<a id="hv2-accept-limits"></a>
**HV2: Limits while accepting.** When HL25 is reached, the server **must** close
the oldest unfinished handshake, and when HL23 is reached the oldest connection
without a request in progress, and accept the new one. A request is in progress
once its head is complete. Only when there is none it stops accepting until a
place is free. A connection beyond HL30 is closed at once.

_Rationale:_ If the server only stopped accepting, one peer with a few hundred
silent connections would lock out everybody. When the system runs out of
descriptors or memory it **must** wait 100 ms and try again, and never spin or
stop for good.

<a id="hv3-version"></a>
**HV3: Version.** Over TLS the server **must** speak the version negotiated by
ALPN, offering `h2` and `http/1.1`. Over clear text it speaks HTTP/1.1, and
HTTP/2 only when configured for clients that start with its preface.

<a id="hv4-slow-peers"></a>
**HV4: Slow peers.** HL3 **must** cover the time from the first byte of a head to
its end, and on a new connection from the end of the handshake. When it passes,
the server answers 408 and closes; if no byte of a head has arrived, it closes
without an answer, because a client could take it for the answer to its next
request. HL13 and HL14 **must** be applied per stream, on receiving a body and on
sending a response. None of them is extended by the arrival of a byte except as
HL13 says.

<a id="hv5-other-protocol"></a>
**HV5: The wrong protocol.** When a clear-text request arrives on a TLS listener,
the server **must** answer 400 in clear text and close. When a TLS handshake
arrives on a clear-text listener, it closes.

## 2. Requests and responses

<a id="hv6-request"></a>
**HV6: The request.** The handler receives the method, the target, the fields, the
authority the client asked for, the peer's address and whether the connection is
encrypted. A method that the library does not know is handed on as its text;
`CONNECT` is answered with 501. The authority **must** be present and valid, from
`:authority`, an absolute target or `Host`, except in HTTP/1.0.

<a id="hv7-body"></a>
**HV7: The body.** The handler reads the body with a maximum it gives. When the
announced or received length exceeds it, the read **must** fail, and the server
answers 413 unless the handler has started a response. After the handler
returned, an unread body is drained within HL22 or the connection closes, or on
HTTP/2 and HTTP/3 the stream is ended with the code for "no error".

<a id="hv8-response"></a>
**HV8: The response.** A handler **must** send at most one final head, with a
status from 200 to 599, then body pieces, then trailers. It may give the length
beforehand. When the whole body is given in one call the server **must** send
head and body together with a `Content-Length`. Writing suspends the handler
while the client does not read.

<a id="hv9-broken-response"></a>
**HV9: A broken response.** When a handler fails or returns without a final head,
the server **must** answer 500 with an empty body. When it fails after the head
was sent, or gave fewer bytes than announced, the server **must** make the
message visibly incomplete: reset the stream, or close an HTTP/1.1 connection
without the last chunk. The error's text goes to the observer, never to the
client.

<a id="hv10-cancellation"></a>
**HV10: Cancellation.** When the client resets the stream or the connection, or a
send fails, the handler's scope **must** be cancelled. To notice it on HTTP/1.1,
the driver keeps a receive open while the handler runs. An orderly end of the
client's sending direction after a complete request **must not** cancel: such a
client may still wait for the answer. The stream's slot stays taken until the
handler has returned ([H2S4](./http2.md#h2s4-slots)).

<a id="hv11-automatic-answers"></a>
**HV11: Answers of the server itself.** For requests that never reach a handler
the server **must** use the status that the violated rule names, `Connection:
close` on HTTP/1.1, and an empty body. It adds a `Date` field to every final
response, computed at most once per second, and no `Server` field.

<a id="hv12-tls-config"></a>
**HV12: Certificates.** The TLS configuration of a running server **may** be
replaced; later handshakes use the new one.

## 3. Ending and observing

<a id="hv13-shutdown"></a>
**HV13: Shutdown.** `shutdown(grace)` **must** stop accepting at once, close idle
connections, announce the end on the others
([H2F6](./http2.md#h2f6-shutdown), `Connection: close`), let running exchanges
finish for at most `grace`, then cancel what is left, and return when all is
closed.

<a id="hv14-observer"></a>
**HV14: Observer.** An observer, a template parameter as in
[HC37](./client.md#hc37-hooks), **must** learn of every connection that opens and
closes, with the reason, and of every request, including those refused before a
handler ran: time, peer, method, target, status, bytes sent, duration. Strings
from the client are given as received, with their unprintable bytes to be escaped
by whoever writes them; `writeEscaped` does so.

_Rationale:_ A flood of refused requests is invisible in a log that is written
when a request completes.

## 4. Upgrades

<a id="hv15-upgrade"></a>
**HV15: Upgrade.** A handler **may** answer an [offer](./http1.md#h1u3-server) by
accepting it with the fields of the 101, and gets the connection as a byte
stream. The connection belongs to the handler, which runs until the other
protocol has ended. It goes on counting against HL23 and HL30; HL13, HL14 and
HL21 no longer apply. A handler that does not accept answers as if there were no
offer. At [shutdown](#hv13-shutdown) a handler that holds such a connection is
told at once, so that it can say goodbye in its own protocol, and is cancelled
after the grace time like any other.
