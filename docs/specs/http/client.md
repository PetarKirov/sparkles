---
status: accepted
owner: sparkles:http-event-horizon
reviewed: 2026-12-31
---

# `sparkles:http-event-horizon` — The client

## Introduction

This page specifies the HTTP client that runs on the Sparkles event loop. A
program that wants a resource thinks of one call. Behind it are a name to resolve,
several addresses, a handshake, perhaps an existing connection that may have died
a moment ago, a request that may or may not have arrived, and a body of unknown
size. The client handles the ordinary cases itself and reports those that the
program must decide.

Clients in wide use make many of those decisions silently: they follow a redirect
to another host, repeat a request, read a proxy from the environment, decompress
whatever arrives. Each is convenient, and each has caused security flaws in
programs whose authors did not know it was enabled. This client does only what a
request needs, returns redirects and failures as values, and offers the
conveniences as options of the configuration. It repeats a request by itself only
when the server cannot have acted on it, or when a reused connection died and
repeating is harmless; every other retry must be turned on, and the result shows
each attempt.

It runs on one event loop and belongs to a scope, a block that ends only when
every fiber started in it has ended: its background fibers, such as the readers of
HTTP/2 connections, cannot outlive it. It is generic over the
[capabilities](../event-horizon/SPEC.md#_10-capabilities-and-effect-rows) for
network, clock and resolver, so a test runs the same client on a simulated network
in virtual time. For programs without an event loop there is a blocking entry
point. The client keeps no cookies and no cache, because both are policy of the
program, and the byte formats are specified in the pages for
[HTTP/1.1](./http1.md), [HTTP/2](./http2.md) and [HTTP/3](./http3.md).

Section 1 covers a request and its response, section 2 bodies, section 3
connections and the pool, section 4 deadlines and cancellation, section 5 retries,
section 6 redirects and credentials, section 7 proxies and address filters,
section 8 decoding, section 9 observation, section 10 the blocking entry point.
Checks are in [testing.md](./testing.md#client).

## 1. Exchanges

<a id="hc1-scope"></a>
**HC1: Scope.** `withHttpClient!body(exec, env, config, filter)` **must** create a client, run
`body` with it, and close every connection and end every fiber of the client
before it returns, on success, failure and cancellation. A client is used on the
loop that created it.

<a id="hc2-order"></a>
**HC2: Order of decisions.** For every attempt the client **must** decide in this
order: parse the URL; check the scheme; choose the proxy; look for a pooled
connection; resolve; filter addresses; connect; TLS; attach credentials; send. A
redirect or a retry **must** start again at the first step. A redirect produces a
new request (method, URL, fields and body, by [HC27](#hc27-following)), and later
redirects and retries start from that one. Nothing of the connection of an earlier
attempt is used, and a credential that was dropped stays dropped. A field that the
program set itself goes before a credential for the same field, and a credential of
the request before one of the client.

<a id="hc3-send"></a>
**HC3: `send`.** `send(request, body)` **must** return when the final head has
arrived. If the request's body is not finished then, and was not stopped by
[H1C5](./http1.md#h1c5-early-response) or
[H2S6](./http2.md#h2s6-end-without-body), the operations of the response continue
sending it while they wait for the response's bytes. The source is borrowed until
its end or until the response is dropped, and the types **must not** let it end
earlier. The response **must** say whether the request's body was sent completely,
is unfinished or was stopped, and `finishRequest()` sends the rest without
reading. Dropping the response cancels a `next()` of the source that is in
progress and waits until it has ended. `get(url)` is `send` without a body.

_Rationale:_ A server may answer while it reads. If `send` waited for the end of
the upload, nobody would read the answer, and both sides would wait for ever.

<a id="hc4-open"></a>
**HC4: `open`.** For exchanges in which the program decides when to write each
piece, `open(request)` **must** return an exchange with separate operations to
write body pieces, to finish the body, and to receive the response. On HTTP/1.1
reading and writing at once needs two fibers of the caller, as on HTTP/2. The pieces
are gone once they are written, so the client **must** return a redirect instead of
following it, and repeat nothing after the first piece.

<a id="hc5-response-owns"></a>
**HC5: The response owns its exchange.** A `Response` is move-only. While it
exists, its head is valid, and its stream or connection is in use. Dropping it
**must** release both: an HTTP/2 or HTTP/3 stream that has not ended is reset
with the code for cancellation; an HTTP/1.1 connection is drained within HL22
by the client's own fiber or closed.

<a id="hc6-status"></a>
**HC6: Any status is a response.** A final status **must** be returned as a
response and never as an error, 4xx and 5xx included.

<a id="hc7-default-fields"></a>
**HC7: Fields added.** The client **must** add to a request only the fields of
[HM5](./messages.md#hm5-owned-fields), `Accept-Encoding` when decoding is on, and
`User-Agent`, which is `sparkles-http` unless the configuration names another text
or none ([HTTP-D19](./decisions.md#http-d19-a-default-user-agent-accepted)).

## 2. Bodies

<a id="hc8-reading"></a>
**HC8: Reading.** `response.read()` **must** return the next piece of the body, a
slice valid until the next operation on the response, or an empty slice at the
proven end of the message. A message that ended early gives an error, after
which every read gives the same error.

<a id="hc9-read-all"></a>
**HC9: Reading all.** `readAll(buffer, maximum)` **must** require a maximum, fail
with `limit` as soon as the length is known to exceed it, and leave in the
buffer what was read until then. There is no form without a maximum.

<a id="hc10-sources"></a>
**HC10: Sources.** A request body is any type with `length()`, which may be
unknown, and `next()`, which returns the next piece and lends it until the
following call. Two optional operations add abilities: `rewind()` makes the body
[replayable](../../glossary.md#replayable), and `released(n)` reports how many
bytes the connection no longer needs, which allows lending beyond the next call.
Slices of bytes and files are provided as sources and are replayable.

<a id="hc11-backpressure"></a>
**HC11: Backpressure.** While the program does not read, the client **must** hold
no more of the body than the stream's window. Over HTTP/1.1 it stops reading from
the connection when its receive buffer is full. Over HTTP/2 and HTTP/3 it always
reads the connection and withholds only the stream's credit, because other
streams, acknowledgements and window updates arrive on it. It asks a source for a
piece only when the connection can take it.

## 3. Connections

<a id="hc12-pool-key"></a>
**HC12: Who may share.** A pooled connection **must** serve only requests with an
equal origin and an equal [route](#_7-routes), which is direct, a named proxy with its
credentials, or the path of a Unix-domain socket. Trust, client certificate and address filter are fixed for the life
of the client and shared by all its connections. A request that needs other
settings needs another client.

<a id="hc13-no-coalescing"></a>
**HC13: One origin per connection.** The client **must not** use a connection for
an origin other than the one it was opened for, even if the certificate covers
both.

<a id="hc14-proof"></a>
**HC14: Proof before reuse.** An HTTP/1.1 connection returns to the pool only by
[H1C2](./http1.md#h1c2-reuse). While idle it **must** be watched, and closed at
the first byte or end that arrives, or after HL21. At checkout the client **must**
first take every completion that is already there, so that an end that has arrived
is seen. An HTTP/2 connection serves new requests until it is going away, out of
stream numbers or failed.

<a id="hc15-checkout"></a>
**HC15: Choice.** Among idle connections the most recently used one **must** be
taken. When none is free and HL23 allows, a new one is opened. When only the total
of HL23 is reached, the connection of another origin that has been idle longest
**must** be closed for it. Otherwise the request waits, first come first served
within its origin, up to HL24. A connection that becomes idle when nobody of its
own origin waits is closed for the longest waiter of another. A waiting request
**must** take whichever comes first, a new connection or one that became free, and
the other then serves the next one or stays in the pool.

<a id="hc16-first-contact"></a>
**HC16: First contact.** While the first connection to an `https` origin has not
yet negotiated its version, further requests to that origin **must** wait for it.
If it is HTTP/2 they share it; otherwise they open connections of their own. The
connection being opened belongs to the client: when the request that started it is
cancelled it goes on while others wait for which none is being opened. It is limited by the connect time of the
client's configuration, or of the request that started it if that is longer, and a
request's own limit ends only that request's wait. When the request that started it has
gone, the connection is for the one that has waited longest, whose own limit starts
then. When the last connection that is
being opened for them fails, every waiting request **must** fail with that error, one
attempt being counted for each. What the client remembers about an origin (its version,
its [retry budget](#hc24-policy), a broken path) it keeps for at most 256 origins,
dropping the oldest.

<a id="hc17-stream-limit"></a>
**HC17: At the stream limit.** When an HTTP/2 connection has no free stream, a
request **must** wait for one. With the option `extraConnections = n` the client
**may** instead open up to `n` more connections to that origin.

<a id="hc18-versions"></a>
**HC18: Versions.** For `https` the client **must** offer `h2` and `http/1.1`, or
the subset its configuration names, and speak what the server chose; no choice
means HTTP/1.1. For `http` it speaks HTTP/1.1.

<a id="hc19-dead-dials"></a>
**HC19: Bounded dialling.** Reconnecting **must** count against the attempts of
the requests that need it. A server that accepts and immediately ends
connections cannot make one request cause more connections than HC23 allows.

## 4. Deadlines and cancellation

<a id="hc20-phases"></a>
**HC20: Phases.** The client **must** apply these limits, each changeable per
client and per request:

| Phase                                        | Default | Starts                                                      |
| -------------------------------------------- | ------- | ----------------------------------------------------------- |
| connect: resolution, race, proxy tunnel, TLS | 10 s    | when dialling starts                                        |
| head (HL3)                                   | 30 s    | when the request is sent; interim responses do not reset it |
| body (HL13)                                  | 30 s    | at each byte of progress, sending and receiving             |
| waiting for a connection or stream           | none    | —                                                           |
| the whole exchange                           | none    | when `send` is called                                       |

The time while the program itself does not read, or its body source has nothing to
give, counts for none of the phases. Only the limit for the whole exchange goes on then:
it is a time on the clock, and a program that sets it wants to be done by then. Progress in sending is seen in steps of at most 32 KiB:
a step that the transport accepts as a whole counts, and a part of one does not. The deadline of an enclosing scope bounds
everything.

<a id="hc21-cancel"></a>
**HC21: Cancellation.** Cancelling the caller's scope at any point **must**
return `cancelled`, leave no operation, buffer or handle behind, and not disturb
other exchanges. An HTTP/1.1 connection with an unfinished exchange is closed.

## 5. Retries

A request that failed may have been carried out. Whether to repeat it depends on
that, on the method, and on whether its body still exists.

<a id="hc22-unprocessed"></a>
**HC22: Provably unprocessed.** A request that failed with [`processed =
no`](./SPEC.md#hx19-processed) **must** be sent again, whatever its method, if its
body is replayable or none of it was read. This is about requests that had a
connection; for one that got none, [HC24](#hc24-policy) decides. It may use the same
connection, if that still takes requests. When the server refuses a request that was sent before its
settings arrived, the client **must** repeat it as soon as those settings leave a
stream free, and count no attempt.

<a id="hc23-stale"></a>
**HC23: Dead reused connection.** When a connection taken from the pool fails
before any byte of a response arrived, the client **must** repeat an idempotent
request (`GET`, `HEAD`, `OPTIONS`, `TRACE`, `PUT`, `DELETE`) with a replayable
body once, on a new connection. A request with another method is not repeated,
unless the program marked it as `repeatable`. One call of `send` makes at most
three attempts for each step of a chain of redirects, or as many as a
[retry policy](#hc24-policy) names.

<a id="hc24-policy"></a>
**HC24: Retry policy.** Repeating after status 429, 503 or a failure to connect is
off. The option `RetryPolicy` turns it on, with a number of attempts, random
delays that double up to a cap, `Retry-After` honoured up to that cap, and a
budget per origin and route of one repetition for ten requests, ten being there at
the start. A response whose `Retry-After` exceeds the cap is final. The policy applies
to idempotent requests, and to others only if they are marked `repeatable`, a failure
to connect included.

<a id="hc25-attempts"></a>
**HC25: Visible attempts.** The result, success or failure, **must** say how many
attempts were made and why each earlier one failed.

## 6. Redirects and credentials

<a id="hc26-off"></a>
**HC26: Off by default.** A redirect **must** be returned as a response like any
other. With `followRedirects = n` the client follows up to `n`, ten being the
usual value and 50 the largest: the client has to remember each request of a chain.

<a id="hc27-following"></a>
**HC27: Following.** When following, the client **must**: resolve `Location` by
[HU5](./messages.md#hu5-references); refuse a step from `https` to `http`; send
301 and 302 after `POST`, and 303 after any method but `HEAD`, as `GET` without a
body and its fields; repeat method and body for 307 and 308, if the body is
replayable; and stop when it would send the same method to the same URL, fragment
aside, a second time. The body of a response that it follows is drained within
HL22 or its stream reset. When it stops for any of these reasons it **must**
return the last redirect response together with the reason.

<a id="hc28-credentials"></a>
**HC28: Credentials belong to an origin.** A credential given to a request or to
the client **must** name its [origin](./messages.md#hu3-origin), and be sent only
to an equal one. Sensitive fields that the program set directly count as
credentials for the origin of the first URL. Once a chain of redirects has left
that origin, they **must not** be sent again, even if the chain returns.

<a id="hc29-url-secrets"></a>
**HC29: No referrer.** The client **must not** send a `Referer` field.

## 7. Routes

<a id="hc30-explicit-proxy"></a>
**HC30: Explicit proxy.** A proxy is used only when the configuration names it.
`proxyFromEnvironment()` reads `http_proxy`, `https_proxy`, `all_proxy` and
`no_proxy`, lower case first, and returns a configuration or an error for a value
it cannot parse. It **must** ignore `HTTP_PROXY` in upper case when
`REQUEST_METHOD` or `GATEWAY_INTERFACE` is set, and on Windows, whose variables have no
case, `http_proxy` as well. The grammar of `no_proxy` is that
of Go's [`httpproxy`](https://pkg.go.dev/golang.org/x/net/http/httpproxy#Config).
The URL of a proxy, unlike other URLs, **may** contain user information, which
becomes the proxy's credential.

_Rationale:_ A server that runs programs through CGI turns a request's `Proxy`
field into that upper-case variable, which lets a visitor choose the proxy.

<a id="hc31-proxy-use"></a>
**HC31: Using a proxy.** For `http` URLs the client **must** send the absolute URL
to the proxy; for `https` URLs it opens a tunnel with `CONNECT`, naming host and
port always, and verifies the origin's certificate inside. Bytes behind the head
of the answer, before the client has sent anything into the tunnel, **must** fail
it. A `CONNECT` response other than 2xx **must** be an error of kind `proxy`, with
its status, and never appear as the origin's response. Proxy credentials go only
to the proxy, and origin credentials never into the tunnel request. The connection
to the proxy itself is in clear text; other proxies are out of scope.

<a id="hc32-address-filter"></a>
**HC32: Address filter.** The configuration **may** hold one filter for the life
of the client, applied by [EHN30](../event-horizon/networking.md#ehn30-filter) to
every connection including the one to a proxy. Two are provided: none, which is
the default, and `publicAddressesOnly`, which allows what
[EHN4](../event-horizon/networking.md#ehn4-reachability) calls globally
reachable. With a proxy the filter sees the proxy's address only, and
`publicAddressesOnly` together with a proxy **must** be refused when the client
is created.

_Rationale:_ Behind a proxy the client does not learn the origin's address, so
the protection a caller expects from that filter would be absent.

<a id="hc40-unix"></a>
**HC40: Unix-domain socket.** A request and the client's configuration **may** name the
path of a [Unix-domain socket](../event-horizon/networking.md#ehn47-unix-streams) as the
route to one origin. The client **must** then connect to that path, and neither resolve
the host nor use a proxy nor apply the address filter for that origin. Everything else
follows the URL as usual: the `Host` field, TLS with its name for `https`, and
credentials. The route belongs to the origin for which it was named. A redirect to
another origin **must not** go through the socket, nor to a Unix-domain socket by any
text in `Location`. On a system without these sockets the exchange fails as
`invalidRequest`.

_Rationale:_ Local servers listen on a file so that its permissions decide who may connect.
No scheme for such URLs is standard, and a scheme that the client understood would let any
URL from outside reach local services. So the program names the path beside the URL.

## 8. Decoding

<a id="hc33-decoding-off"></a>
**HC33: Off by default.** Without decoding the client **must** send no
`Accept-Encoding` and deliver the body as received.

<a id="hc34-decoding"></a>
**HC34: Decoding.** `config.decode!Decoder(maximum)` **must** take the largest decoded
size, offer `gzip`, `br` and `zstd` as far as they are built into the decoder, and
accept one coding per response, `x-gzip` being `gzip` and `identity` being none. A
second coding, a coding that was not offered, and data after the end of the coded
stream are errors. Members of `gzip` and frames of `zstd` that follow each other are
one stream, as their formats say. The errors appear when the body is read. The program
sees the decoded body, and that decoding took place; `Content-Length` and
`Content-Encoding` of the head stay visible and describe the coded body. A
response without a body is not decoded, and a coded body of no bytes is an empty one.
A request that carries a `Range` offers no coding, and its response is not decoded.
The same holds for a request whose program set `Accept-Encoding` itself.

_Rationale:_ The program names the decoder's type, that of `sparkles:content-coding` as
a rule, so a program that does not decode links no library for it.

<a id="hc35-decoding-memory"></a>
**HC35: Bounded decoding.** A decoder **must** write into a buffer of fixed size
per step, check the maximum before delivering a step, and use at most 9 MiB of
memory for `gzip` and `zstd`, and 17 MiB for `br`, whose format allows a window of
16 MiB that common tools use. Data that declares a larger window is refused before
the window is allocated.

## 9. Upgrades

<a id="hc39-upgrade"></a>
**HC39: Upgrade.** `upgrade(request, protocol)` **must** send the request with an
[offer](./http1.md#h1u1-offer) and return either the connection or, when the
server did not accept, the response. The connection arrives with the head of the
101, is owned by the caller, and is a
[byte stream](../event-horizon/networking.md#ehn42-same-code) whose first bytes
are those that came behind that head. Everything up to the head follows the rules
of any request: address filter, credentials, retries, redirects, phases and
timings. In particular:

- For `https` the client **must** offer only `http/1.1` in the TLS handshake, and
  use no HTTP/2 connection to that origin.
- Through a proxy the client **must** open a tunnel for `http` URLs too, because
  `Connection` and `Upgrade` end at the next hop.
- After the head, no limit or deadline of this library applies to the connection.
  It never returns to the pool, and counts against HL23 until it is closed.

## 10. Observation

<a id="hc36-timings"></a>
**HC36: Timings.** Each attempt **must** record monotonic times in a fixed
structure: queued, connection obtained, resolved, connected, TLS done, head sent,
body sent, first byte, head complete, body complete, and whether the connection
was reused, the version and the address. Reading it costs no allocation.

<a id="hc37-hooks"></a>
**HC37: Hooks.** An observer is a template parameter with optional operations at
the start and end of requests, attempts and connections. An operation that the
observer does not have **must** cost nothing. An observer **may** add fields to an
attempt, for trace context, and **must not** be able to read the fields that are there.
It never receives sensitive values or query strings.

## 11. The blocking entry point

<a id="hc38-blocking"></a>
**HC38: Blocking.** `BlockingClient` **must** offer the operations of the client to
code without an event loop, by running a loop of its own on the calling thread
during each call, except [upgrades](#hc39-upgrade), whose connection needs a loop
of the program. Connections stay in its pool between calls; an idle connection
is examined at the next call. Used from inside a running loop it **must** fail
with an error of the caller instead of blocking that loop. Creating the client
**may** allocate from the garbage collector, because creating a loop does; no later
operation does. What a function of the program throws during a call **must** come out
of that call. After an `Exception` the client can be used as before; after an `Error`, which
may have skipped the cleanup of the program, every call fails.
