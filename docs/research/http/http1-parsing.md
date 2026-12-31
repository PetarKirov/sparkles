# Parsing HTTP/1.1

The decisions an HTTP/1.1 parser cannot avoid, what six parsers decided, which scanning techniques they use, and how much any of it costs next to the I/O around it.

| Field           | Value                                                                                                                                                                                                       |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Question        | Which inputs must be refused, replaced or tolerated; how should the bytes be scanned; what does the choice cost                                                                                             |
| Normative text  | [RFC 9112][rfc9112] (syntax, framing), [RFC 9110][rfc9110] (fields, semantics)                                                                                                                              |
| Parsers read    | [picohttpparser][pico], [httparse][httparse], [llhttp][llhttp] 9.5, [h11][h11], Go [`net/http`][gosrc], [Kestrel][kestrel]; also [uWebSockets][uws], [h2o][h2o], [hyper][hyper]                             |
| Experiment      | [`header-scan.d`](./codec-experiments/header-scan.d)                                                                                                                                                        |
| Companion pages | [Message framing](./concepts.md#message-framing), [request smuggling](./concepts.md#request-smuggling), [HPACK](./hpack.md), [the current Sparkles code](./sparkles-baseline.md), [security](./security.md) |

**Last reviewed:** December 30, 2026

---

## Overview

### What it solves

An HTTP/1.1 message has no length prefix. A receiver learns where it ends by parsing text, and two receivers that parse the same octets differently disagree about where the next message begins. That disagreement is [request smuggling](./concepts.md#request-smuggling). Most of the "lenient or strict" decisions below exist because of it, and so the parser has two jobs of unequal weight:

1. **Framing** must have one possible reading. Every ambiguity that can move a message boundary is an error.
2. **Speed** matters only where the parser is a visible share of a request. The [measurements](#measured) show that this is less often than the literature suggests, and that the expensive mistake is not a slow scan but a repeated one.

### What the evidence says, in short

- The grammar leaves a client and a server with different duties. A server must refuse some things (whitespace before the colon) that a client is not told to refuse, and a user agent must _repair_ one thing (folded lines) that a server may refuse. One strictness setting for both is wrong.
- Line endings differ by layer. RFC 9112 lets a recipient take a bare LF in the start-line and in fields. It does not in chunk framing, and a proposal to allow it there was rejected with the words "The difference was intentional" ([erratum 7633][errata7633]).
- `pcmpestri`, the instruction that made picohttpparser famous, is no longer what a new parser would use. httparse replaced it with plain compares, and in our measurement SSE2 compares beat it on every input, with no CPU feature beyond baseline x86-64.
- The parser can cost 40 to 160 ns per typical head, against about 280 ns for one trivial system call on the same machine. Receiving the head in 16-byte pieces and starting again each time costs 180 µs.

---

## The grammar as a list of decisions

### What the RFC says

The recommendations in the last column apply to `sparkles:http`. "Refuse" for a server means status 400 and closing the connection; for a client it means failing the request and not returning the connection to the [pool](./concepts.md#connection-pool).

| Id  | Decision                                           | RFC text and strength                                                                                                                                                      | Recommended for Sparkles                                                                         |
| --- | -------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| P1  | Empty lines before the start-line                  | Server SHOULD ignore at least one CRLF ([§2.2][r2.2]). On an idle client connection, data that is only CRLF may be discarded, anything else SHOULD close it ([§9.2][r9.2]) | Server: skip up to four CRLF. Client: discard CRLF, close on anything else                       |
| P2  | Bare LF ending the start-line or a field line      | Recipient MAY recognize it ([§2.2][r2.2])                                                                                                                                  | Server: refuse. Client: accept, since nothing behind it re-parses the message                    |
| P3  | Bare CR inside the head                            | MUST be treated as invalid or replaced by SP ([§2.2][r2.2])                                                                                                                | Refuse                                                                                           |
| P4  | Whitespace between start-line and first field      | MUST reject, or consume those lines unprocessed ([§2.2][r2.2])                                                                                                             | Refuse                                                                                           |
| P5  | Whitespace between field name and colon            | Server MUST reject with 400; a proxy MUST remove it from a response ([§5.1][r5.1])                                                                                         | Refuse on both sides. The RFC gives a client no rule                                             |
| P6  | Folded field line (`obs-fold`)                     | Server MUST reject with 400 or replace with SP; a user agent MUST replace with SP ([§5.2][r5.2])                                                                           | Server: refuse. Client: overwrite CRLF and the whitespace with SP, in place, in the owned buffer |
| P7  | Octets of a field name                             | `token`: letters, digits and 15 symbols ([RFC 9110 §5.6.2][r110-562])                                                                                                      | Refuse anything else                                                                             |
| P8  | Octets of a field value                            | CR, LF, NUL: MUST reject or replace with SP. Other CTL: invalid, MAY be retained. 0x80 and above: opaque ([RFC 9110 §5.5][r110-55])                                        | Refuse every CTL but HTAB. Never decode 0x80 and above                                           |
| P9  | Octets of the request-target                       | RFC 3986 characters, no whitespace. Invalid: SHOULD answer 400 or redirect, SHOULD NOT repair ([§3.2][r3.2])                                                               | Refuse outside 0x21 to 0x7E                                                                      |
| P10 | HTTP-version                                       | `HTTP/` DIGIT `.` DIGIT, case-sensitive ([§2.3][r2.3]). A higher minor version SHOULD be handled as the highest known one ([RFC 9110 §2.5][r110-25])                       | `HTTP/1.` digit; 0 is HTTP/1.0, all others are HTTP/1.1. Another major: 505                      |
| P11 | More than one SP inside the start-line             | Grammar: one SP. MAY parse on whitespace, with a warning about smuggling ([§3][r3])                                                                                        | Refuse                                                                                           |
| P12 | Status line with no SP after the code              | Server MUST send that SP; a client SHOULD ignore the reason ([§4][r4])                                                                                                     | Client: accept. Discard the reason phrase                                                        |
| P13 | `Host`                                             | Missing in 1.1, repeated, or invalid: server MUST answer 400 ([§3.2][r3.2])                                                                                                | Enforce, but in the message layer, not the tokenizer                                             |
| P14 | `Content-Length`                                   | `1*DIGIT`; recipient MUST prevent overflow. A list of identical values: reject or collapse ([RFC 9110 §8.6][r110-86])                                                      | Digits only, 63 bits. Collapse identical repeats, refuse everything else                         |
| P15 | `Content-Length` together with `Transfer-Encoding` | `Transfer-Encoding` wins; "ought to be handled as an error"; a server MUST close afterwards ([§6.1][r6.1], [§6.3][r6.3])                                                   | Server: refuse. Client: use `Transfer-Encoding`, then close                                      |
| P16 | `Transfer-Encoding` where `chunked` is not final   | Request: MUST answer 400 and close. Response: read to close ([§6.3][r6.3]). In HTTP/1.0: framing is faulty, close after ([§6.1][r6.1])                                     | Follow the text. Unknown coding in a request: 501                                                |
| P17 | `chunk-size`                                       | Recipients MUST anticipate large numerals and prevent overflow ([§7.1][r7.1])                                                                                              | 1 to 16 hex digits, value at most 2^63 - 1                                                       |
| P18 | Line endings in chunk framing                      | CRLF only; [erratum 7633][errata7633] asked for bare LF and was rejected                                                                                                   | Refuse bare LF on both sides, inside extensions as well                                          |
| P19 | Chunk extensions                                   | MUST ignore unrecognized ones; a server ought to limit their total length ([§7.1.1][r7.1.1])                                                                               | Skip, with a budget of 16 KiB of framing overhead per body                                       |
| P20 | Trailer section                                    | MAY be discarded; MUST NOT be merged into the header section unless the field's definition permits ([§7.1.2][r7.1.2])                                                      | Same field rules as the head, separate list, own size limit ([trailers](./concepts.md#trailers)) |
| P21 | Status codes from 600 to 999                       | Invalid, but a client SHOULD treat them as 5xx ([RFC 9110 §15][r110-15])                                                                                                   | Accept three digits from 100 up                                                                  |

### What the parsers do

Defaults only. "Fold" in P6 means the parser joins the lines with SP.

| Id  | picohttpparser                                 | httparse                          | llhttp 9.5, no lenient flags           | h11                                          | Go `net/http`                                                        | Kestrel                                          |
| --- | ---------------------------------------------- | --------------------------------- | -------------------------------------- | -------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------ |
| P1  | [skips one][pico-empty]                        | [skips any number][hp-empty]      | [skips any run of CR and LF][ll-start] | [error][h11-empty]                           | server: [up to 4 octets, only after a POST][go-server]               | [skips any run][ks-empty]                        |
| P2  | [accepts][pico-eol]                            | [accepts][hp-headers]             | [refuses][ll-lf]                       | [accepts][h11-blank]                         | accepts                                                              | [accepts by default][ks-lf]                      |
| P5  | [refuses][pico-name]                           | [refuses][hp-headers]             | [refuses][ll-colon]                    | refuses                                      | [server refuses][go-server]; [client keeps the name as is][go-canon] | [refuses][ks-header]                             |
| P6  | [returns a header with a null name][pico-name] | refuses; opt-in for responses     | [refuses][ll-fold]                     | [folds][h11-fold]                            | [folds][go-fold]                                                     | refuses                                          |
| P8  | [refuses CTL but HTAB][pico-eol]               | refuses CTL but HTAB              | [refuses CTL but HTAB][ll-chars]       | [refuses NUL and whitespace only][h11-value] | [refuses CTL but HTAB][go-value]                                     | [refuses NUL, CR, LF only][ks-value]             |
| P9  | accepts 0x80 and above                         | [accepts valid UTF-8][hp-uri]     | [ASCII only][ll-url]                   | [0x21 to 0x7E][h11-line]                     | [refuses CTL][go-url]                                                | not checked here                                 |
| P10 | [`1.` and any digit][pico-version]             | [1.0, 1.1][hp-version]            | [0.9, 1.0, 1.1, 2.0][ll-version]       | [any digits][h11-line]                       | [any digits][go-version], server then answers 505                    | 1.0, 1.1                                         |
| P11 | [accepts][pico-spaces]                         | refuses                           | [accepts][ll-spaces]                   | [refuses][h11-line]                          | [refuses][go-line]                                                   | [accepts before the version][ks-spaces]          |
| P15 | no opinion                                     | no opinion                        | [refuses][ll-tecl]                     | [`Transfer-Encoding` wins][h11-framing]      | [`Transfer-Encoding` wins, then closes][go-framing]                  | [`Transfer-Encoding` wins, then closes][ks-tecl] |
| P17 | [16 digits][pico-chunk]                        | [16 digits][hp-chunk]             | [checked multiply-add][ll-size]        | [20 digits][h11-chunk]                       | [16 digits][go-hex]                                                  | [8 digits, at most 2^31 - 1][ks-size]            |
| P18 | [refuses; trailers accept bare LF][pico-chunk] | [refuses][hp-ext]                 | [refuses][ll-size]                     | [refuses][h11-crlf]                          | [refuses, citing the erratum][go-chunk]                              | [refuses][ks-suffix]                             |
| P19 | skips; [overhead guard][pico-overhead]         | [skips any octets but LF][hp-ext] | [parses the grammar][ll-ext]           | [skips][h11-chunk]                           | [skips; excess budget][go-excess]                                    | [refuses][ks-ext]                                |

Five details in the table deserve words.

**Bare LF and the difference between layers.** Four of six accept a bare LF in the head. In chunk lines all six refuse, and Go's comment says why ([`chunked.go`][go-chunk]):

> RFC 9112 permits parsers to accept a bare \n as a line ending in headers, but not in chunked encoding lines. See https://www.rfc-editor.org/errata/eid7633, which explicitly rejects a clarification permitting \n as a chunk terminator.

httparse is blunter: some other parsers wrongly take the newline as the end of the chunk size, "Since this can result in possible message smuggling, we choose to reject that specific byte" ([`lib.rs`][hp-ext]).

**Kestrel refuses a feature the RFC says to ignore.** A request with a chunk extension is answered with an error unless [`EnableChunkedExtensions`][ks-options] is set. That contradicts the "MUST ignore" of §7.1.1 and is still a defensible default for a server: extensions are almost unused, and the total-length limit the RFC asks for becomes zero.

**A nameless header is a trap.** picohttpparser reports a folded line as an entry whose `name` is null. An embedder that forgets the case dereferences null or drops half a value. A result type should not be able to say "header without a name".

**Checking the terminator of a chunk's data.** h11 before 0.16.0 consumed the two octets after chunk data without looking at them, which made a smuggling chain possible behind a proxy with a complementary bug: [CVE-2025-43859][h11-cve]. The fix is one [comparison][h11-footer]. Two octets that "must be" CRLF still have to be compared.

**A minor version is not a reason to fail.** httparse compares the eight version octets with two constants and refuses `HTTP/1.2`. The RFC's rule is to treat it as 1.1. picohttpparser reports the digit and leaves the question to the caller, which is the better primitive.

### How long is the body

[RFC 9112 §6.3][r6.3] gives eight rules in order. As a function over what the parser and the connection know:

| Step | Condition                                     | Body                                                                                              |
| ---- | --------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| 1    | Response to HEAD, or status 1xx, 204, 304     | None, whatever the fields say                                                                     |
| 2    | 2xx response to CONNECT                       | None: the connection is a [tunnel](./concepts.md#upgrade-and-connect). Ignore both framing fields |
| 3    | Both `Transfer-Encoding` and `Content-Length` | See P15                                                                                           |
| 4    | `Transfer-Encoding`, final coding `chunked`   | Chunked                                                                                           |
| 4a   | `Transfer-Encoding`, other final coding       | Response: until close. Request: 400, close                                                        |
| 5    | Invalid `Content-Length`                      | Request: 400, close. Response: close, discard. A list of identical values may be collapsed        |
| 6    | Valid `Content-Length`                        | That many octets. A connection that closes early leaves an incomplete message                     |
| 7    | Request without either                        | None                                                                                              |
| 8    | Response without either                       | Until close                                                                                       |

Three consequences for the API:

- Rules 1 and 2 need the request method, so a response parser cannot decide alone. llhttp makes the embedder answer from a [callback][ll-head], h11 passes [`request_method`][h11-framing], and hyper keeps it in the connection state. For a sans-I/O core the method of each outstanding request belongs to the connection object, next to the pipeline order.
- "Until close" cannot tell the end from truncation. [§8][r8] calls such a message complete "unless an error was indicated by the underlying connection", with an incomplete TLS close as the example. The body reader therefore has to see how the transport ended, not only that it did.
- llhttp decides rule 1 from a [list of status codes][ll-body]: 100, 101, 102, 103, 204 and 304. Ours tests the range `status < 200`, because new 1xx codes have been registered before.

Octets after the body belong to the next message. On a client with no outstanding request they belong to nobody, and [§9.2][r9.2] says to close.

---

## Techniques

### State machine or find-the-delimiter

| Shape                       | Examples                                   | Partial input                                               | Vectorizes                                   |
| --------------------------- | ------------------------------------------ | ----------------------------------------------------------- | -------------------------------------------- |
| One state per octet         | llhttp, `http_parser`, [nginx](./nginx.md) | Resumes at any octet, keeps a few integers of state         | Only inside a state, where a span is scanned |
| Find the next delimiter     | picohttpparser, httparse, Kestrel          | Returns "incomplete"; the caller calls again from the start | Naturally                                    |
| Index first, then interpret | [simdjson](../parsing/simdjson.md)         | Needs a whole block                                         | Completely                                   |

A state machine handles partial input for free and pays a branch per octet. llhttp's generated machine lands in between: it copies nothing, exposes spans that may arrive split across calls, and has SSE4.2 kernels for field values. Those are absent from a plain x86-64 build; a build that asks for them gets both versions and a CPU check on each call ([`api.c`][ll-dispatch]). Its README reports 1777 MB/s against 695 MB/s for the older `http_parser` ([source][ll-readme]).

A delimiter parser is simpler, and yields contiguous slices, which is what an application wants. Its price is the [repeated scan](#the-repeated-scan).

A two-stage parser in simdjson's sense does not fit HTTP heads well. simdjson's first stage pays off because JSON structure is dense and documents are long. A head is a few hundred octets with one delimiter every 30 or so. Cloudflare's variant of picohttpparser is a middle way: it builds the bitmaps for 128 octets at a time, for both the colon and the line end, and consumes them with `tzcnt` ([Krasnov 2014][cf]). They measured 1.79x and 1.68x over `pcmpestri` on a Haswell laptop part with the frequency fixed. Our block-bitmap variant did [not reproduce a gain](#measured) over plain 16-octet compares on Zen 4.

### Range checks in a vector

What a value scan looks for is "any octet below 0x20 except HTAB, or 0x7F". Four ways to ask:

| Technique                             | Used by                                      | Octets per step | Needs             |
| ------------------------------------- | -------------------------------------------- | --------------- | ----------------- |
| SWAR: `(x - k*0x01..) & ~x & 0x80..`  | [httparse][hp-swar], [uWebSockets][uws-swar] | 8               | nothing           |
| `pcmpestri` with range pairs          | [picohttpparser][pico-findchar]              | 16              | SSE4.2            |
| Unsigned compare by `max` and `cmpeq` | [httparse AVX2][hp-avx2], httparse SSE       | 16 or 32        | SSE2 or AVX2      |
| Nibble lookup by byte shuffle         | [httparse NEON][hp-neon], for names          | 16              | SSSE3, NEON, AVX2 |

Range pairs are enough for values and targets. A field name is a scattered set (`tchar` leaves out separators in five places), and there a shuffle does it: look up the low nibble in a table of bitmasks, the high nibble in a table of single bits, and AND them. The same technique validates UTF-8; see [the SIMD catalog](../simd-unicode/utf-algorithms.md).

Three practical lessons are written in the sources:

- **Do not vectorize names on x86.** httparse uses its scalar and SWAR path for names even when AVX2 is present ([`runtime.rs`][hp-runtime]). Most names are shorter than a vector, and a load that finds its delimiter at octet 6 has gained nothing.
- **Below 32 octets, drop to SWAR rather than to SSE.** ([`avx2.rs`][hp-avx2-tail])
- **Advance by a constant.** "Advancing by `advance` before the check makes each load wait for the previous compare to finish" ([`avx2.rs`][hp-avx2-tail]). The data dependency costs more than the wider vector gains.

picohttpparser's token scan hits a limit of `pcmpestri`: the instruction takes eight ranges and `tchar` needs more, so `|` and `~` [stop the vector loop][pico-token] and are re-examined one at a time.

**Reading past the end.** uWebSockets demands [32 writable octets][uws-pad] behind the buffer and writes a [fence][uws-fence] there, `\r` followed by something that is not `\n`, so no loop needs a bounds check. simdjson does the same with padding. The buffers of `sparkles:event-horizon` are owned by the receiver, so the tail could be reserved. `header-scan.d` instead falls to SWAR and then to a table for the last octets, with every input placed against a guard page, and the numbers below include that.

**Target attributes in D.** With `@target("avx2")` on the kernels of a baseline build, LDC inlines them only into functions that carry the attribute too. The program therefore marks the outermost parse function, and the generic parser between them is `pragma(inline, true)`. Built that way, the baseline binary is as fast as one built with `-mcpu=native`. The [run-time CPU check](../simd-unicode/utf-algorithms.md) belongs at that outer function, once per head.

### The repeated scan

A delimiter parser that is told "incomplete" and starts again on the next receive does work proportional to `size² / piece`. A peer that sends one octet per packet chooses the piece. httparse warns in its [documentation][hp-warning]: "avoid retry loops on a growing buffer without size/time limits; CPU usage may grow fast."

| Defence                                                                     | Where                                                                                          |
| --------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Look only for the blank line, resuming three octets before the previous end | [picohttpparser `last_len`][pico-last], [hyper `is_complete_fast`][hyper-fast]                 |
| Remember how far each search got                                            | [h11 `ReceiveBuffer`][h11-search]                                                              |
| State machine                                                               | llhttp                                                                                         |
| Cap on the size of an incomplete head                                       | all; about 408 KiB in [hyper][hyper-buf] and [h2o][h2o-limits], [32 KiB in Kestrel][ks-limits] |
| Deadline for the whole head                                                 | [Kestrel, 30 s][ks-limits]                                                                     |

picohttpparser's comment calls `last_len` "a fast countermeasure againt slowloris" ([source][pico-slowloris]). h2o uses it. The current `sparkles:http` parser searches for the end from octet 0 on every call ([`message.d`][sp-findend]).

A guard changes the first pass too. hyper calls it only when an earlier read was partial, since a head that arrives whole needs no separate search for its end.

### Known headers

| Approach                                                | Who                                                                    | Notes                                                |
| ------------------------------------------------------- | ---------------------------------------------------------------------- | ---------------------------------------------------- |
| Switch on length, then compare words                    | [Kestrel, generated][ks-known]                                         | 2, 4 or 8 octets at a time, folded with `& 0xDFDF..` |
| Switch on length, then on the last octet, then `memcmp` | [h2o, generated][h2o-token]; nghttp2                                   | Name must already be lower case                      |
| Perfect hash                                            | [Kestrel, for method strings][ks-gperf]; [ls-hpack, xxhash][ls-static] |                                                      |
| State machine follows the letters                       | llhttp                                                                 | Only for the headers that affect framing             |
| Bloom filter over names, then a linear search           | [uWebSockets][uws-bloom]                                               | Answers "absent" without a search                    |

The `0xDF` fold clears bit 5 of every octet, which also merges `-` with CR, and `^` with `~`. It is safe only for a name that has already been checked as a `token`, and the constant it is compared with must have been folded the same way.

The parser itself needs very few names: `content-length`, `transfer-encoding`, `connection`, `host`, `upgrade`, `expect`, `trailer`, `te`. A `switch` on length leaves at most two candidates per length. Interning all well-known names as an integer pays when the same field is looked up more than once or is going to [HPACK](./hpack.md), whose static table wants the same number.

### Storing the headers

| Representation                 | Who                                       | Consequence                                                         |
| ------------------------------ | ----------------------------------------- | ------------------------------------------------------------------- |
| Slices, caller's array         | picohttpparser (32 octets each), httparse | No allocation. Invalid after the buffer moves                       |
| Offsets into the buffer        | [hyper][hyper-indices], then `Bytes`      | Survive a move of the buffer; 16 octets each with 32-bit offsets    |
| Bit field over the known names | Kestrel                                   | Constant-time lookup and reset; the values are strings              |
| Map, counted beforehand        | Go                                        | One allocation for the values ([`upcomingHeaderKeys`][go-upcoming]) |

hyper does not zero its array of 100 entries, "this saves a good ~5% on pipeline benchmarks" ([`role.rs`][hyper-indices]). In D that is `= void` on the array and a count. The present [`Request`][sp-request] holds 32 headers by value and is returned by value inside `ParseResult`, about 1 KiB initialised and copied per request, whatever the number of headers.

Offsets are the better fit for a completion-based library. The receive buffer may grow (and move) while a head is incomplete, and a slice taken before that would dangle; an offset does not. dip1000 checks a slice's lifetime against a scope, not against `realloc`.

### Methods and chunks

Comparing the first four octets with `GET ` or `POST` as one integer settles nearly all requests ([httparse][hp-method], [Kestrel][ks-method]). This matters to a server only.

For chunked bodies, picohttpparser decodes [in place][pico-chunk]: data moves down over the framing with `memmove`, and the decoded length comes back. That suits owned buffers, and it needs no output buffer. The alternative that copies nothing is to hand out the runs between the framing as separate slices, which is what [hyper does][hyper-slice]. For a client that forwards to a file or a decompressor the second is cheaper; in-place decoding has one advantage, a contiguous result.

Framing overhead needs its own limit, since a sender can spend many octets of framing per octet of data and never trip a body-size limit:

- Go allows 16 octets per chunk plus twice the data, and fails when the [excess passes 16 KiB][go-excess].
- hyper allows [16 KiB of extensions][hyper-ext] per body, and 16 KiB of trailers.
- picohttpparser fails when overhead has reached [100 KiB and more than about 75 %][pico-overhead] of the input. (The comment beside the code says 80 %.)

Go's formula is the one to copy. It lets a legitimate one-octet-per-chunk stream through and is two integer operations per chunk.

---

## Measured

[`header-scan.d`](./codec-experiments/header-scan.d) instantiates one strict parser (rules P1 to P11 as recommended for a server, no empty-line skip) over five scanners, and times it beside the parser in the tree today and picohttpparser at `dd573d8f`.

**Setup.** AMD Ryzen 9 7940HX (Zen 4), Linux 6.18.26, `performance` governor, other work on the machine, one pinned core. LDC 1.43.0 (LLVM 24), build type `checked` (`-O`, assertions live, no `-mcpu`). picohttpparser from gcc 16.2.0 at `-O3`, with and without `-msse4.2`, through `dlopen`. Median of 31 samples of at least 1 ms.

**Checked before timing.** On all four inputs the five variants and picohttpparser return the same spans. Every proper prefix is reported incomplete. For all 751,616 single-octet mutations the five variants agree with each other, and none accepts what picohttpparser refuses, status codes from 600 up excepted (P21). In the other direction picohttpparser accepts 16,306 mutations that the strict grammar refuses: 8,530 because of a bare LF, 7,680 because of an octet from 0x80 up in the target, 60 because of a folded line, 36 for other reasons.

Nanoseconds per head:

| Variant                      | Request, 703 B | Small JSON response, 134 B | CDN page response, 716 B | Response with a long CSP, 1383 B |
| ---------------------------- | -------------: | -------------------------: | -----------------------: | -------------------------------: |
| `sparkles:http` today        |            583 |                          - |                        - |                                - |
| Octet-class table            |            302 |                         54 |                      329 |                              622 |
| SWAR, 8 octets               |            124 |                         40 |                      182 |                              167 |
| SSE2, 16 octets              |             90 |                         39 |                      156 |                               84 |
| AVX2, 32 octets              |             85 |                         40 |                      160 |                               55 |
| AVX2 block bitmap, 64 octets |            100 |                         45 |                      156 |                               95 |
| picohttpparser, scalar       |            181 |                         48 |                      211 |                              278 |
| picohttpparser, `pcmpestri`  |            113 |                         53 |                      179 |                              107 |

Repeated runs agreed within about 15 %, except for the octet-class table, which came out between 190 and 309 ns on the request. `-mcpu=native -O3` changed no conclusion. The first input is the one in picohttpparser's own [`bench.c`][pico-bench]; the others are synthetic.

What the table says:

- The parser in the tree is about six times slower than an SSE2 parser that checks more. A single pass with a table already halves the time: today's parser walks the head for its end, for each line and for each field, and copies a 1 KiB result.
- SSE2 takes nearly all of the gain. AVX2 is clearly ahead only on the response with one 1,200-octet field, by 29 ns. It is no reason for run-time dispatch in the first version.
- `pcmpestri` is slower than SSE2 compares on all four inputs, though the parsers around them differ in more than the scan.
- Many short fields defeat every technique. The CDN page spends its 156 ns on 19 short names, none of which is worth a vector.

### The same head in pieces

An 8,128-octet response head, delivered in pieces; microseconds until it is parsed:

| Piece, octets | Parse again each time (SSE2) | Search the end from 0, octet by octet | Search the end from the last position |
| ------------: | ---------------------------: | ------------------------------------: | ------------------------------------: |
|             1 |                        2,860 |                                 7,288 |                                   7.7 |
|            16 |                          185 |                                   461 |                                   3.5 |
|           128 |                           23 |                                    59 |                                   3.1 |
|         1,448 |                          2.6 |                                   7.3 |                                   2.5 |

"Search the end from 0" is what `sparkles:http` does now. For an 8 KiB head sent octet by octet it spends 7.3 ms of CPU. The peer sends about 8,000 small packets for that, so it is an amplifier of moderate size, and it grows with the square of the head limit: at a 100 KB limit it would be about 150 times worse.

### Is it worth it

| Cost on the same machine                                       | Time         |
| -------------------------------------------------------------- | ------------ |
| Difference between the SWAR and the SSE2 parser, CDN page      | 25 ns        |
| Difference between today's parser and SSE2, request            | 490 ns       |
| AES-128-GCM over 1,024 octets (`openssl speed`, OpenSSL 3.5.9) | about 200 ns |
| One trivial system call (`getppid`)                            | 278 ns       |
| `send` and `recv` of the CDN head over loopback TCP            | 6,970 ns     |

For a client that performs real I/O, the choice among SWAR, SSE2 and AVX2 is not meaningful: 25 ns is well below one system call, and a network round trip is thousands of times larger again. For a server that answers many pipelined requests per receive from memory, parsing at 90 ns or at 580 ns is visible. The complexity that is always worth having is the resume position, which costs one integer.

---

## Strengths

- **Strict parsing is not slower.** The variants here refuse everything in the recommended column and still match or beat a parser that accepts more.
- **The SSE2 baseline needs no dispatch, no padding and no build flag** on x86-64. NEON is the equivalent baseline on AArch64 (not measured here).
- **Every rule is testable by enumeration.** Single-octet mutation of four realistic heads costs a fraction of a second and finds disagreements between two implementations immediately. The five variants served as each other's oracle.

## Weaknesses

- **Strictness costs interoperability on the client side.** h11 keeps control characters because of real cookies ([`_abnf.py`][h11-value]), an optional reason phrase because of real servers ([`_abnf.py`][h11-reason]), and whitespace after a chunk size for the same reason. Each is one deployed peer that a strict client cannot talk to.
- **The evidence for client leniency is anecdotal.** The sources name issues, not frequencies.
- **Delimiter parsing keeps the whole head in one contiguous buffer** until it is complete.

## Key design decisions and trade-offs

| Decision                                                            | Rationale                                                                                                 | Trade-off                                                              |
| ------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| Delimiter parser with a resume position, not a state machine        | Contiguous slices, small code, vectorizes; the position removes the quadratic case                        | The head must fit in one buffer, with a limit                          |
| SSE2 (NEON on AArch64) with a SWAR tail                             | Within 5 % of AVX2 on ordinary heads, no dispatch                                                         | About 30 ns slower on a kilobyte-long field                            |
| Offsets (32 bits), caller-provided field array                      | Survive growth of the receive buffer; no allocation                                                       | One addition per access, and a buffer to pass along                    |
| Two policies, `client` and `server`, not a list of flags            | The RFC gives the roles different duties; llhttp's [eleven flags][ll-flags] are untestable in combination | A proxy needs the server policy on one side and rewriting on the other |
| Framing decided by one function of (request method, status, fields) | The eight rules are ordered, and every known smuggling bug is a deviation from the order                  | The parser must know the method of the outstanding request             |
| Framing overhead counted, not extensions forbidden                  | Keeps the MUST-ignore rule                                                                                | More state than Kestrel's refusal: one integer                         |

## Open questions

1. Should the client accept bare LF by default? The recommendation above says yes for the head. An intermediary built on the client would have to turn it off.
2. Which head limits? Kestrel uses 8 KiB for the request line, 32 KiB in total and [100 fields][ks-limits]; a client has to accept large `Set-Cookie` and policy headers. [Client policy](./client-policy.md) and [security](./security.md) hold the comparison.
3. Is a 1xx response with framing fields an error or merely bodiless? The RFC says bodiless. A close afterwards would be the cautious reading.

---

## Sources

- RFC 9112 and RFC 9110; erratum 7633 on RFC 9112.
- Sources of the nine implementations at the commits in the links.
- Vlad Krasnov, "Improving PicoHTTPParser further with AVX2", Cloudflare, 2014.
- OSV entry for CVE-2025-43859.
- [`header-scan.d`](./codec-experiments/header-scan.d), run on December 30, 2026.

<!-- References -->

[rfc9112]: https://www.rfc-editor.org/rfc/rfc9112
[rfc9110]: https://www.rfc-editor.org/rfc/rfc9110
[pico]: https://github.com/h2o/picohttpparser
[httparse]: https://github.com/seanmonstar/httparse
[llhttp]: https://github.com/nodejs/llhttp
[h11]: https://github.com/python-hyper/h11
[gosrc]: https://github.com/golang/go
[kestrel]: https://github.com/dotnet/aspnetcore
[uws]: https://github.com/uNetworking/uWebSockets
[h2o]: https://github.com/h2o/h2o
[hyper]: https://github.com/hyperium/hyper
[errata7633]: https://www.rfc-editor.org/errata/eid7633
[r2.2]: https://www.rfc-editor.org/rfc/rfc9112#section-2.2
[r9.2]: https://www.rfc-editor.org/rfc/rfc9112#section-9.2
[r5.1]: https://www.rfc-editor.org/rfc/rfc9112#section-5.1
[r5.2]: https://www.rfc-editor.org/rfc/rfc9112#section-5.2
[r110-562]: https://www.rfc-editor.org/rfc/rfc9110#section-5.6.2
[r110-55]: https://www.rfc-editor.org/rfc/rfc9110#section-5.5
[r3.2]: https://www.rfc-editor.org/rfc/rfc9112#section-3.2
[r2.3]: https://www.rfc-editor.org/rfc/rfc9112#section-2.3
[r110-25]: https://www.rfc-editor.org/rfc/rfc9110#section-2.5
[r3]: https://www.rfc-editor.org/rfc/rfc9112#section-3
[r4]: https://www.rfc-editor.org/rfc/rfc9112#section-4
[r110-86]: https://www.rfc-editor.org/rfc/rfc9110#section-8.6
[r6.1]: https://www.rfc-editor.org/rfc/rfc9112#section-6.1
[r6.3]: https://www.rfc-editor.org/rfc/rfc9112#section-6.3
[r7.1]: https://www.rfc-editor.org/rfc/rfc9112#section-7.1
[r7.1.1]: https://www.rfc-editor.org/rfc/rfc9112#section-7.1.1
[r7.1.2]: https://www.rfc-editor.org/rfc/rfc9112#section-7.1.2
[r110-15]: https://www.rfc-editor.org/rfc/rfc9110#section-15
[pico-empty]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L367-L374
[hp-empty]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L561-L583
[ll-start]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L276-L282
[h11-empty]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_receivebuffer.py#L104-L153
[go-server]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/server.go#L1132-L1169
[ks-empty]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1Connection.cs#L206-L211
[pico-eol]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L142-L203
[hp-headers]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L1013-L1241
[ll-lf]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L329-L331
[h11-blank]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_receivebuffer.py#L44
[ks-lf]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L38-L53
[pico-name]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L323-L343
[ll-colon]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L637-L649
[go-canon]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/textproto/reader.go#L754-L780
[ks-header]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L261-L352
[ll-fold]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L900-L909
[h11-fold]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_readers.py#L43-L61
[go-fold]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/textproto/reader.go#L131-L188
[ll-chars]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/constants.ts#L446-L459
[h11-value]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_abnf.py#L48-L57
[go-value]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/textproto/reader.go#L733-L745
[ks-value]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/HttpUtilities.cs#L116-L140
[hp-uri]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L912-L931
[ll-url]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/constants.ts#L374-L382
[h11-line]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_abnf.py#L82-L91
[go-url]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/url/url.go#L446-L448
[pico-version]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L288-L304
[hp-version]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L764-L791
[ll-version]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L306-L327
[go-version]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/request.go#L924-L949
[pico-spaces]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L380-L388
[ll-spaces]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L445-L450
[go-line]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/request.go#L1134-L1141
[ks-spaces]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpParser.cs#L497-L502
[ll-tecl]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L596-L622
[h11-framing]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_connection.py#L93-L141
[go-framing]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/transfer.go#L716-L731
[ks-tecl]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1MessageBody.cs#L171-L203
[pico-chunk]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L553-L706
[hp-chunk]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L1255-L1328
[ll-size]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L964-L996
[h11-chunk]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_abnf.py#L113-L132
[go-hex]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/chunked.go#L278-L300
[ks-size]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1ChunkedEncodingMessageBody.cs#L508-L536
[hp-ext]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L1310-L1321
[h11-crlf]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_receivebuffer.py#L87-L102
[go-chunk]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/chunked.go#L168-L177
[ks-suffix]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1ChunkedEncodingMessageBody.cs#L466-L475
[pico-overhead]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L699-L704
[ll-ext]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/http.ts#L1011-L1089
[go-excess]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/internal/chunked.go#L63-L82
[ks-ext]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/Http1ChunkedEncodingMessageBody.cs#L343-L364
[ks-options]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/KestrelServerOptions.cs#L31-L51
[h11-cve]: https://api.osv.dev/v1/vulns/CVE-2025-43859
[h11-footer]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_readers.py#L162-L172
[ll-head]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L141-L145
[r8]: https://www.rfc-editor.org/rfc/rfc9112#section-8
[ll-body]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/native/http.c#L37-L113
[ll-dispatch]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/native/api.c#L125-L158
[ll-readme]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/README.md#L29-L38
[cf]: https://blog.cloudflare.com/improving-picohttpparser-further-with-avx2/
[hp-swar]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/swar.rs#L111-L133
[uws-swar]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L231-L249
[pico-findchar]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L113-L140
[hp-avx2]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/avx2.rs#L83-L140
[hp-neon]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/neon.rs#L52-L122
[hp-runtime]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/runtime.rs#L33-L35
[hp-avx2-tail]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/simd/avx2.rs#L14-L19
[pico-token]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L253-L285
[uws-pad]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L42
[uws-fence]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L510-L513
[hp-warning]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L552-L554
[pico-last]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L205-L231
[hyper-fast]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L97-L118
[h11-search]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_receivebuffer.py#L15-L19
[hyper-buf]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/io.rs#L20-L23
[h2o-limits]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/include/h2o/header.h#L32-L53
[ks-limits]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/KestrelServerLimits.cs#L16-L39
[pico-slowloris]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/picohttpparser.c#L423-L427
[sp-findend]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L149-L158
[ks-known]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Http/HttpHeaders.Generated.cs#L7514-L7574
[h2o-token]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/token_table.h#L275-L300
[ks-gperf]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/HttpUtilities.cs#L253-L300
[ls-static]: https://github.com/litespeedtech/ls-hpack/blob/e3d2b4e2cb2f3f99360f8e55260cf52e572b63fc/lshpack.c#L420-L505
[uws-bloom]: https://github.com/uNetworking/uWebSockets/blob/830999c9468fbf799fec21f54bac4be4de351c6e/src/HttpParser.h#L528-L538
[hyper-indices]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/role.rs#L158-L166
[go-upcoming]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/textproto/reader.go#L628-L660
[sp-request]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/http/src/sparkles/http/message.d#L45-L56
[hp-method]: https://github.com/seanmonstar/httparse/blob/d84af96289472e4ae1f9f71b87eed885c2c6bd9b/src/lib.rs#L797-L824
[ks-method]: https://github.com/dotnet/aspnetcore/blob/f7aa657fa4966c986ff0176efde9715035e2d494/src/Servers/Kestrel/Core/src/Internal/Infrastructure/HttpUtilities.cs#L196-L243
[hyper-slice]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L484-L496
[hyper-ext]: https://github.com/hyperium/hyper/blob/600df4ee23e7a387ca9e7ef45bfe63c2fd2761a4/src/proto/h1/decode.rs#L17-L25
[pico-bench]: https://github.com/h2o/picohttpparser/blob/dd573d8fa9264c646a400e96ce9f07dea6f156e4/bench.c#L31-L46
[h11-reason]: https://github.com/python-hyper/h11/blob/db194cfc436a6f803cc5f0640029f5453d025f0e/h11/_abnf.py#L104-L109
[ll-flags]: https://github.com/nodejs/llhttp/blob/a3fe8677cf6ce7a01df77013df69367ec3f95faa/src/llhttp/constants.ts#L71-L83
