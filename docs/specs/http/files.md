---
status: accepted
owner: sparkles:http-event-horizon
reviewed: 2026-12-31
---

# `sparkles:http-event-horizon` — Serving files

## Introduction

This page specifies a request handler that serves the files of one directory.
Turning a URL into a file is where small servers fail. The path arrives encoded; a
careless server decodes it twice, or checks it before decoding. A symbolic link
leads out of the directory. Windows reads `file::$DATA` as the content of `file`,
`COM1` as a device, and `GIT~1` as a short name for another file. The published
flaws of file servers are nearly all a difference between two readings of one name.

The handler, the function that answers a request, decodes each part of the path once
and checks it. It then opens the file through a [directory
capability](../../glossary.md#directory-capability) of the
[VFS](../base/vfs/SPEC.md), the Sparkles file system library. That handle cannot
reach outside its directory, no matter what the name or a link says. The handler
never checks a path and then opens it by path, so the file cannot be swapped in
between. The rest is HTTP: conditional requests, a single byte range, and files
compressed in advance.

The handler does not list directories and chooses no policy about hosts, logging or
certificates; [`http-server`](../http-server/SPEC.md) does. It never writes, because
writing needs a model of who may write what. It does not compress while it serves,
because that costs time on every request and files compressed in advance do not, and
it does not send several ranges, which few clients ask for and which have been used
to overload servers. The pure parts (splitting a target, preconditions, ranges,
`Accept-Encoding`, content types) are functions over values that a program can use
for its own content.

Section 1 maps a target to a file, section 2 defines the answer, section 3 sends it.
Checks are in [testing.md](./testing.md#files). The measurements behind the choices
are in the [research on static files](../../research/http/static-files.md).

## 1. From target to file

<a id="hf1-names"></a>
**HF1: Names.** The handler **must** split the path of the target, after its leading
`/`, at `/`, then percent-decode each part once, and refuse with 404 the whole
target when a part: is invalid as an encoding; is `.` or `..`; contains `/`, NUL or
a control byte after decoding; fails the VFS's [name
rules](../base/vfs/SPEC.md#vfo1-names); or on Windows contains `\` or `:`, ends in a
dot or space, or is a device name. An empty part is refused except the last, which
marks a directory. Nothing is normalized.

<a id="hf2-beneath"></a>
**HF2: Beneath the root.** The file **must** be opened by one operation beneath
the root handle, with the root's policy:
[`VFO13`](../base/vfs/SPEC.md#vfo13-open-a-file-by-path). The default policy
follows links that stay beneath the root and refuses the others; `none` follows
no link. Index files, variants and every other file the handler opens go through
the same function.

<a id="hf3-hidden"></a>
**HF3: Hidden names.** A name that begins with a dot **must** be answered with 404,
unless the option allows it; `.well-known` as the first name of the path is allowed,
and names below it are checked like others. The check applies to the names of the
request. A link that leads to a hidden file beneath the root is served, because the
owner of the tree made it.

<a id="hf4-aliases"></a>
**HF4: Other spellings.** When a part contains `~`, or the volume ignores case, the
handler **must** serve the file only if its directory lists exactly the name that
was asked for. The names of a directory **may** be remembered while its identity and
change time are the same.

_Rationale:_ On volumes with short names `GIT~1` opens `.git`, and where case is
ignored `.GIT` does. Asking the directory for its own spelling closes both without
a list of patterns.

<a id="hf5-regular"></a>
**HF5: Regular files only.** Anything but a regular file or a directory **must** be
404, without blocking on a pipe or a device.

<a id="hf6-directories"></a>
**HF6: Directories.** A target that names a directory without a final `/` **must**
be redirected with 302 to the relative reference `./name/`, with the name encoded
and the query kept. With the final `/`, the handler serves `index.html` if there is
one, and otherwise calls the program's directory function with the open directory;
without such a function it answers 404. A file with a final `/` is 404.

## 2. The answer

<a id="hf7-methods"></a>
**HF7: Methods.** `GET` and `HEAD` are served; every other method **must** get 405
with `Allow`. A `HEAD` answer has the fields of the `GET` answer.

<a id="hf8-validators"></a>
**HF8: Validators.** `ETag` **must** be made from size, modification time, change
time, file number and coding, as a strong tag. When the change time is less than
3 s before the answer, neither `ETag` nor `Last-Modified` is sent. `Last-Modified` is
also left out for a time at or before second 1, or in the future.

_Rationale:_ Two saves in quick succession can leave the same time on a file. After
3 s any later write gets another time on every file system examined.

<a id="hf9-preconditions"></a>
**HF9: Preconditions.** They **must** be evaluated in the order of
[RFC 9110 §13.2.2](https://www.rfc-editor.org/rfc/rfc9110#section-13.2.2), after the
file was opened, and give 304 or 412.

<a id="hf10-range"></a>
**HF10: One range.** For a `GET` with one valid byte range that starts within the
file the handler **must** answer 206; for one that starts at or behind the end, 416
with the size; for anything else, the whole file. The whole file is also the answer
to several ranges, to any range of an empty file, and to an `If-Range` that does not
match strongly, which is examined before the range.

<a id="hf11-variants"></a>
**HF11: Variants.** With the option on, the handler **must** serve `name.zst`,
`name.br` or `name.gz` instead of `name` when the client's `Accept-Encoding`, with
its weights, prefers one of them, the variant passes HF2 to HF5, and it is not older
than the original. The answer then has the type of the original, and the coding,
length and tag of the variant. Every answer for a file for which a variant is
possible **must** carry `Vary: Accept-Encoding`, 304 included.

<a id="hf12-types"></a>
**HF12: Types.** The type **must** come from the extension by a table, with
`charset=utf-8` for text, and `application/octet-stream` where the table has no
entry. Content is never examined. `X-Content-Type-Options: nosniff` and the
configured `Cache-Control`, `no-cache` by default, are always sent.

## 3. Sending

<a id="hf13-bounded"></a>
**HF13: Bounded reading.** A file **must** be read in pieces of at most 256 KiB, by
[positional reads](../base/vfs/SPEC.md#vfo14-positional-read), off the loop's thread
or by the ring, one piece ahead of what was sent. A piece **must** be read only when
the stream has credit to send it, and be no larger than that credit, but at least 4
KiB or the rest of the file; HL31 bounds the pieces of a connection. A file that
fits one piece is sent together with its head.

<a id="hf14-changed"></a>
**HF14: Files that change.** The handler **must** never send more bytes than it
announced. When the file ends early, or its modification time differs from the one
in the head before the last piece is sent, the answer **must** be made incomplete as
in [HV9](./server.md#hv9-broken-response).

_Rationale:_ A file replaced by renaming another over it keeps its content and its
modification time for whoever has it open, so that such a download completes. The
change time is not compared, because the renaming changes it on some file systems.
The cost is that a log of more than one piece cannot be fetched while it grows.

<a id="hf15-root"></a>
**HF15: The root can be replaced.** `replaceRoot` **must** make later requests use
another root handle. Requests in progress keep theirs.

<a id="hf16-exhaustion"></a>
**HF16: Out of descriptors.** When no more files can be opened the answer **must** be
503, not 404.
