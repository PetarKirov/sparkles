---
status: accepted
owner: sparkles:http
reviewed: 2026-12-31
---

# `sparkles:http` — Messages, URLs and origins

## Introduction

The three versions of HTTP differ in how they put a message on the wire and
agree on what it means. This page defines that common part: a request, a
response, their fields, and the URL and origin that decide where a request goes
and which secrets may go with it. The [engines](./SPEC.md#_5-engines) translate
between these values and bytes. The client, the server and every policy see only
the values.

Two ideas shape the page. Validation belongs to the values, so that a field that
would break a message on the wire cannot be constructed, whichever version sends
it. And a URL is parsed once: every later stage uses the parsed origin (scheme,
host and port) and never looks at the text again, because two parsers that
disagree about a host are a way around every check that depends on it.

Only `http` and `https` URLs with ASCII host names are covered. Other schemes
are other protocols, and converting international names needs large tables and a
policy for look-alikes
([HTTP-Q2](./decisions.md#http-q2-internationalized-host-names)). Requirements
for messages come first, then the length of a body, then URLs. Checks are listed
in [testing.md](./testing.md#messages).

## 1. Messages

<a id="hm1-head"></a>
**HM1: Heads.** A request head **must** consist of a method, a
[target](#hm9-targets) and fields; a response head of a status from 100 to 999
and fields. The reason phrase of HTTP/1.1 is read past and not reported. The
version is a property of the exchange, not of the head.

<a id="hm2-fields"></a>
**HM2: Fields.** Fields **must** keep their order and their repetitions. Lookup
by name ignores ASCII case. `get(name)` returns the value of a field that occurs
once, and an error when it occurs more often; `all(name)` iterates over the
occurrences. There is no operation that silently picks one of several. Several
`Cookie` fields of a received HTTP/2 or HTTP/3 head **must** be joined with `; `
into one, because those versions let a client split them.

<a id="hm3-valid-names"></a>
**HM3: Names.** A field name and a method **must** be a non-empty `token` of
[RFC 9110 §5.6.2](https://www.rfc-editor.org/rfc/rfc9110#section-5.6.2). HTTP/2
and HTTP/3 heads are sent in lower case, and an upper-case letter in a received
one is malformed.

<a id="hm4-valid-values"></a>
**HM4: Values.** A field value **must not** contain a control byte other than
horizontal tab, nor begin or end with a space or tab. Bytes from 0x80 up are
passed through and never decoded. The rule holds for received values and for
values the program supplies; the latter fail with `invalidRequest` before any
byte is sent.

_Rationale:_ A line feed in a value that a program copied from its input is
how a second header or a second response is injected.

<a id="hm5-owned-fields"></a>
**HM5: Fields the library owns.** The program **must not** set `Host`,
`Content-Length`, `Transfer-Encoding`, `Connection`, `Keep-Alive`,
`Proxy-Connection`, `Upgrade`, `TE`, `Trailer`, `Expect` or a pseudo-header as a
field, nor `Accept-Encoding` while decoding is on. The library derives them from
the URL, the body, the version and the options, and `Upgrade` from the
[operation for upgrades](./client.md#hc39-upgrade). Setting one is an error of the
caller.

<a id="hm6-lifetime"></a>
**HM6: Lifetime.** The head of a message **must** stay valid until its exchange
ends, independent of how much of the body was read. It lives in one block that
belongs to the exchange, whose size counts against HL1 and HL2.

<a id="hm7-trailers"></a>
**HM7: Trailers.** Trailers **must** be a separate list, available after the
body's end and never merged into the head. Framing and routing fields and
credentials in trailers are dropped.

<a id="hm8-sensitive"></a>
**HM8: Sensitive fields.** A field **may** be marked sensitive. `Authorization`,
`Proxy-Authorization`, `Cookie` and `Set-Cookie` always are. A sensitive value
**must** be sent as never-indexed on HTTP/2 and HTTP/3, and **must not** appear
in an error, a log or a diagnostic hook.

<a id="hm9-targets"></a>
**HM9: Targets.** A request target **must** be one of: a path with an optional
query, an absolute `http` or `https` URL, an authority (for `CONNECT`), or an
asterisk (for `OPTIONS`). Received targets **must** consist of the bytes 0x21 to
0x7E without `#`. The handler gets path and query as they were sent, and the
authority apart from them. From an absolute URL a server takes the authority and
ignores `Host`; an empty path in it is `/`.

## 2. The length of a body

Where a body ends decides where the next message begins. One function decides
it, for the client and the server.

<a id="hm10-one-function"></a>
**HM10: One decision.** `bodyLength(role, request method, status, fields)`
**must** be the only place where the framing of an HTTP/1.1 body is decided, and
apply the first matching row:

| Step | Condition                                                        | Client receives a response          | Server receives a request |
| ---- | ---------------------------------------------------------------- | ----------------------------------- | ------------------------- |
| 1    | Response to `HEAD`; status 100 to 199, 204, 304                  | no body                             | —                         |
| 2    | Status 200 to 299 for `CONNECT`                                  | no body; the connection is a tunnel | —                         |
| 3    | `Transfer-Encoding` in an HTTP/1.0 message                       | refuse                              | refuse, 400               |
| 4    | `Transfer-Encoding` does not end in `chunked`, or names it twice | refuse                              | refuse, 400               |
| 5    | `Transfer-Encoding` names another coding before `chunked`        | refuse                              | refuse, 501               |
| 6    | `chunked` alone, and a `Content-Length`                          | chunked, then close                 | refuse, 400               |
| 7    | `chunked` alone                                                  | chunked                             | chunked                   |
| 8    | `Content-Length` is invalid, or values differ                    | refuse                              | refuse, 400               |
| 9    | `Content-Length` is valid                                        | that many bytes                     | that many bytes           |
| 10   | Neither                                                          | until the connection closes         | no body                   |

Codings are compared without case, over all `Transfer-Encoding` fields as one
list. A lone `identity` falls under row 4.

_Rationale:_ Rows 4 and 5 are, for the client, stricter than [RFC 9112
§6.3](https://www.rfc-editor.org/rfc/rfc9112#section-6.3), which lets a client
read until close. No server the [research](../../research/http/http1-parsing.md)
looked at sends another transfer coding unasked, and this library never asks.

<a id="hm11-content-length"></a>
**HM11: `Content-Length`.** A valid value is one to nineteen decimal digits, at
most 2<sup>63</sup>−1. Repeated fields and lists **must** be accepted only if
every element is byte for byte equal. Signs, spaces inside, and an empty element
are invalid.

<a id="hm12-length-kept"></a>
**HM12: The promise is kept.** On HTTP/2 and HTTP/3 a `Content-Length` that does
not equal the bytes received **must** fail the exchange as malformed, except for
a message that has no body by row 1. On every version, a sender whose body
source gives more or fewer bytes than announced **must** fail the exchange and
never send the surplus.

<a id="hm13-no-body-methods"></a>
**HM13: Bodies on `GET` and `HEAD`.** A server **must** frame such a body like
any other, and hand it to the handler. An option refuses it with 400.

## 3. URLs and origins

<a id="hu1-parser"></a>
**HU1: Strict parser.** `parseUrl` **must** accept absolute `http` and `https`
URLs in the syntax of [RFC 3986](https://www.rfc-editor.org/rfc/rfc3986) and
nothing else, except that `[` and `]` are accepted in the query and sent as they
are, because many programs use them there. It repairs nothing: spaces,
backslashes, control bytes and bytes from 0x80 up are errors. The segments `.`
and `..` are removed as in RFC 3986 §5.2.4, and an empty path becomes `/`. The
fragment is accepted and never sent. User information before the host **must**
be refused.

<a id="hu2-host"></a>
**HU2: Hosts.** A host is a name of ASCII letters, digits, hyphens and
underscores in dot-separated labels of at most 63 bytes and 253 in total, an
IPv4 address of four decimal fields, or a bracketed IPv6 address. A name whose
last label is numeric or begins with `0x`, and that is not such an address,
**must** be refused. A percent-encoded host is refused. Names in `xn--` form
pass unchanged; other internationalized names are out of scope
([HTTP-Q2](./decisions.md#http-q2-internationalized-host-names)).

<a id="hu3-origin"></a>
**HU3: Origin.** An `Origin` **must** consist of the scheme, the canonical host
(lower case, IPv6 in canonical text) and the port, with the scheme's default
filled in. Two origins are equal when all three are. A trailing dot is kept:
`example.org.` is another origin than `example.org`, because resolution can lead
the two to different machines. TLS checks both against the name without the dot.

<a id="hu4-single-source"></a>
**HU4: One source.** Pool lookup, resolution, the address filter, the TLS name,
the `Host` field and `:authority`, credential checks and the proxy decision
**must** read the parsed `Origin`. No stage after parsing accepts the text of a
URL.

<a id="hu5-references"></a>
**HU5: References.** Resolving a `Location` **must** follow
[RFC 3986 §5.2](https://www.rfc-editor.org/rfc/rfc3986#section-5.2) with the
parsed URL of the request as base, and then apply HU1 and HU2 to the result.

<a id="hu6-building"></a>
**HU6: Building.** `UrlBuilder` **must** percent-encode the segments and query
values it is given, so that no value changes the structure of the URL. A
segment `.` or `..` given as data is an error, because no encoding of it
survives normalization.
