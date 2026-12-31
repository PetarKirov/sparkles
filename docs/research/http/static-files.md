# Serving static files

Twelve static file servers read side by side, and what they teach a first `apps/http-server` on `sparkles:http`: which files a URL may reach, when a cached copy is still good, how a range is answered, and which defaults are safe to ship.

| Field                 | Value                                                                                                                                                                                                                                                                                   |
| --------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Libraries and daemons | [nginx][r-nginx] 1.31.12 (static module), [Caddy][r-caddy] `file_server`, [Go][r-go] `net/http`, [h2o][r-h2o] file handler                                                                                                                                                              |
| Command-line servers  | [static-web-server][r-sws] 3.0.0-beta.7 (SWS), [miniserve][r-mini] 0.35.0, [dufs][r-dufs] 0.49.0, [simple-http-server][r-shs] 0.8.1, [darkhttpd][r-dark], [Python `http.server`][r-py], [npm `http-server`][r-nhs] 14.1.2, [`serve`][r-serve] 14.2.8 with [`serve-handler`][r-sh] 6.1.8 |
| Standard              | [RFC 9110][r9110] (semantics, conditional requests, ranges), [RFC 9111][r9111] (caching)                                                                                                                                                                                                |
| Runnable evidence     | [`open-cost.d`][x-open], [`file-changes.d`][x-changes], Linux 6.18.26, Ryzen 9 7940HX                                                                                                                                                                                                   |
| Read first            | [Safe path traversal][spt], [Kernel I/O][kio], [Security][sec]                                                                                                                                                                                                                          |

**Last reviewed:** December 31, 2026

## What decides the design

1. **Containment by the kernel is free.** Opening a three-name path beneath a held root with `openat2(RESOLVE_BENEATH)` costs 2.4 µs, the same as a plain `open`. Canonicalizing and comparing prefixes costs 6.8 µs and leaves a race.
2. **A time stamp in nanoseconds is not a strong validator.** On ZFS, 99.5% of same-size rewrites left size and nanosecond time unchanged. The remedy is to send no validator for a file that changed in the last seconds.
3. **A held root goes stale.** Build tools delete and recreate their output directory; the server's descriptor then finds nothing. The root must be opened again when its path names another directory.
4. **All eight command-line servers listen on every interface by default**, and none creates a certificate. A loopback default and a throwaway certificate would set ours apart at little cost.
5. **Most advisories come from features next to the file path**: a compressed variant, a cache, a listing or a log that skips the check the main path makes.

---

## Survey

### Defaults

| Server             | Listens on (default)                    | Symbolic links                                              | Names with a leading dot                      | Listing            | Compression                                             |
| ------------------ | --------------------------------------- | ----------------------------------------------------------- | --------------------------------------------- | ------------------ | ------------------------------------------------------- |
| nginx              | [port 80][ng-conf]                      | [followed][ng-core-dflt]                                    | served                                        | off                | `gzip_static` [off][ng-gz-off]                          |
| Caddy              | [`:80`][ca-listen]                      | [followed][ca-root]                                         | served, unless in `hide`                      | `--browse`         | [zstd and gzip on the fly][ca-enc]; sidecars by flag    |
| Go                 | library                                 | [followed, out of the root too][go-dir]; not with `os.Root` | [served][go-dir]                              | always             | none                                                    |
| h2o                | configured                              | followed                                                    | served                                        | configured         | [sidecars, `br`, `zst`, `gz`][h2-variants] when enabled |
| SWS                | [`::`][sws-host], port 8080             | [refused][sws-links]                                        | [404][sws-hidden]                             | [off][sws-listing] | [on the fly][sws-comp] and [sidecars][sws-static]       |
| miniserve          | [all][mini-ifaces], 8080                | [followed][mini-links]                                      | [refused][RUSTSEC-2026-0443] by `actix-files` | on, its purpose    | [off][mini-comp]                                        |
| dufs               | [all][dufs-addrs], 5000                 | [refused when they leave the root][dufs-guard]              | served                                        | on                 | none                                                    |
| simple-http-server | [`0.0.0.0:8000`][shs-ip]                | followed                                                    | served                                        | on                 | [per extension][shs-comp], without `Vary`               |
| darkhttpd          | [all][dark-dflt], 8080 or 80 as root    | followed                                                    | [served][dark-dot]                            | on                 | none                                                    |
| Python             | [all][py-bind], 8000                    | followed                                                    | served                                        | on                 | none                                                    |
| npm `http-server`  | [`::`][nhs-host], 8080 or the next free | followed                                                    | served                                        | [on][nhs-dflt]     | sidecars, [off][nhs-dflt]                               |
| `serve`            | [all][serve-listen], 3000 or random     | [an option, off][sh-opt]                                    | served; `.git` [not listed][sh-hide]          | on                 | on the fly, on                                          |

### HTTP behaviour

| Server             | `ETag`                                                            | `If-Range`                             | Several ranges                                               | Default `Cache-Control`                        |
| ------------------ | ----------------------------------------------------------------- | -------------------------------------- | ------------------------------------------------------------ | ---------------------------------------------- |
| nginx              | strong form, [mtime in seconds, size][ng-etag]                    | [exact][ng-ifrange]                    | [multipart until the sum passes the size][ng-sum]            | none                                           |
| Caddy              | strong form, [mtime in ns, size][ca-etag]                         | Go's                                   | Go's                                                         | none                                           |
| Go                 | the caller's                                                      | [exact][go-ifrange]                    | multipart, at most [200][go-max], and [the sum rule][go-sum] | none                                           |
| h2o                | strong form, [mtime in seconds, size][h2-etag]                    | tag exact, [date "not older"][h2-cond] | [the sum rule and 200][h2-ranges]                            | none                                           |
| SWS                | [weak][sws-etag], mtime in ns, size                               | a weak tag never matches               | [the first satisfiable one][sws-range]                       | [one year for scripts, styles, images][sws-cc] |
| miniserve          | from `actix-files` (not read)                                     | —                                      | —                                                            | —                                              |
| dufs               | strong form, [mtime in ns, size, device, inode][dufs-etag]        | [exact][dufs-ifrange]                  | multipart, at most [32][dufs-max], duplicates dropped        | [`no-cache`][dufs-cc]                          |
| simple-http-server | [weak][shs-etag], mtime in seconds, size                          | [weak comparison][shs-ifrange]         | [the first][shs-range]                                       | [`public`, one week][shs-cc]                   |
| darkhttpd          | none                                                              | —                                      | [the first][dark-range]                                      | none                                           |
| Python             | none                                                              | no ranges                              | no ranges                                                    | none                                           |
| npm `http-server`  | [weak by default][nhs-opts], [inode, size, mtime in ms][nhs-etag] | [not supported][nhs-range]             | [the first; a suffix range gets 416][nhs-range]              | [one hour][nhs-3600]                           |
| `serve`            | [SHA-1 of the content][sh-sha], on first use                      | [not supported yet][sh-range]          | the first                                                    | none                                           |

A sample of what the standard already forbids: simple-http-server decides 304 [before it looks at the method][shs-304] and sends it without `ETag` or `Cache-Control`, which [a 304 must repeat][r9110-304]. h2o compares `If-None-Match` [strongly][h2-cond]; [§13.1.2][r9110-inm] asks for the weak comparison. Go answers 416 to [a range unit it does not know][go-unit]; an origin server [must ignore it][r9110-range].

---

## From URL to file

### Decode once, name by name

[RFC 9110 §17.3][r9110-names] states the problem: a server "needs to avoid accessing names that have a special significance to the system". The published failures are almost all differences between two readings of one path:

- `/private%5csecret.txt` did not match Caddy's rule for `/private/*`, but Windows [opened the file below it][GHSA-qrp7-cvwr-j2c6].
- `c:` inside a path made Rust's `PathBuf` start again at a drive in [tower-http][GHSA-qrqq-9c63-xfrg] and [warp][GHSA-8v4j-7jgf-5rg9]. SWS now [skips such segments][sws-sanitize] where it could refuse them.
- `file::$DATA` returned the source of a script on [nginx for Windows][CVE-2010-2263]; a trailing dot or `$index_allocation` [passed its access rules][CVE-2011-4963]. nginx now compares the name with [what `GetLongPathNameW` returns][ng-win32].
- `COM1` opened a serial port through [Go's `http.Dir`][GO-2022-1143].
- `ENV~1` and `GIT~1` reach `.env` and `.git` where the volume keeps 8.3 names: [actix-files][RUSTSEC-2026-0443], November 2026, and [SWS][GHSA-6j8m-4pp3-m5v9], which reports it for FAT mounted on Linux too.
- `/.GIT` passed a filter for `.git` on a volume that ignores case in [Caddy][GHSA-j8px-rmrx-76h9], as in [`serve`][GHSA-686g-3xr3-x4x6] eight years earlier.

dufs has the cleanest order: [split on the raw slash, decode each segment, then refuse][dufs-resolve] an empty name, `.`, `..`, a slash or a NUL. It then goes one step further and [looks up every segment in its parent's listing][dufs-exact], so that no alias of any kind matches. That costs a directory read per name. SWS reads the directory [only for a segment containing `~`][sws-alias].

### Containment is a property of the open

Caddy says plainly what checking a string can give ([`staticfiles.go#L112-L115`][ca-root]):

> _"Note that a site root is not a sandbox. Although the file server does sanitize the request URI to prevent directory traversal, files (including links) within the site root may be directly accessed based on the request path."_

SWS and dufs add `canonicalize` and a prefix comparison. SWS measured that as [about 18% of its samples][sws-canon] and now caches positive answers for up to 60 seconds, a window its own comments discuss. miniserve [tests each component for being a link][mini-filter]. Checking a path and then opening it by name leaves a gap in any program. The [safe path traversal survey][spt-cmp] compares the alternatives; `openat2` is the one where check and open are the same step.

[`open-cost.d`][x-open] measures what each choice costs, name cache warm, in nanoseconds per request. Each figure is the median of nine rounds on `tmpfs`; three runs agreed within 3%. On ZFS an open costs 0.3 to 0.5 µs more:

| Path to an open file whose size is known        | 1 name | 3 names | 8 names |
| ----------------------------------------------- | ------ | ------- | ------- |
| Decoding the request path alone                 | 18     | 44      | 102     |
| Join strings, `open`                            | 2,359  | 2,453   | 2,710   |
| `stat`, then `open`                             | 3,276  | 3,458   | 3,899   |
| `openat2(RESOLVE_BENEATH)`                      | 2,305  | 2,413   | 2,669   |
| … with `RESOLVE_NO_SYMLINKS`                    | 2,296  | 2,405   | 2,663   |
| `openat` per component, `O_NOFOLLOW`            | 2,158  | 4,933   | 11,512  |
| `realpath`, compare the prefix, `open`          | 5,184  | 6,819   | 11,763  |
| `sparkles` VFS today: `walk`, then `openFile`   | 2,727  | 4,777   | 5,052   |
| `openat2`, then `pread` of 4 KiB                | 2,912  | 3,023   | 3,278   |
| `pread` of 4 KiB from a descriptor already held | 503    | 498     | 501     |

`RESOLVE_CACHED`, which fails instead of blocking, costs the same as the call without it. It needs a fallback: the kernel also answers `EAGAIN` for a cached path while anything on the machine is being mounted, in any mount namespace. The experiment ran into that on a busy CI host. A cold name cache was not measured. The last two rows bound what a cache of open files can save: about 2.5 µs per request.

### What `libs/` has, and what it lacks

`sparkles.base.vfs` is the safe-open primitive to use: `openRoot` gives a directory handle, [`checkName`][sp-checkname] refuses the Windows names above, and the native backend resolves [with `RESOLVE_BENEATH`][sp-openat2] on Linux, `NtCreateFile` on Windows and a component walk elsewhere. `RingVfs` runs the same operations from a fiber. `sparkles:fileset-tools` copies trees over the same interface and adds nothing a server needs. Gaps, in order of need:

1. **No open of a whole path as a file.** `walk` yields a directory, then [`openFile`][sp-openfile] takes one name: two opens and a close, 4.8 µs where 2.4 would do.
2. **The last link is always refused.** Decision [DV6][sp-dv6] defers following it. A file server whose root contains `latest.js -> app-1f3a.js` needs it. Gaps 1 and 2 are closed by one operation, an `openFile` for a relative path under the root's symlink policy.
3. **No positional read.** [`File.read`][sp-read] moves the file offset; a range needs `pread`, or the borrowed descriptor and the ring.
4. **`RingVfs` sends [file opens and reads to the thread pool][sp-ringvfs]**, so a cached 4 KiB read pays for a hand-over between threads. The ring can do both natively.
5. **Mount points are refused by default**, and the resolver then adds [`RESOLVE_NO_XDEV`][sp-openat2]. A served tree may well hold a ZFS dataset or a bind mount. Only an administrator creates one, so the server should set `crossMounts`.
6. **8.3 aliases** pass `checkName`.
7. **Signals** are [Linux only][sp-signals] in `event-horizon`; macOS and Windows need theirs for a graceful stop.

---

## Is the client's copy still good?

### Validators from a file's status

A strong validator ["changes value whenever a change occurs to the representation data"][r9110-weak]. A tag built from metadata is strong only as far as the file system's clock is fine. Caddy's source argues that it is fine enough ([`staticfiles.go#L833-L861`][ca-etag]):

> _"The ext4 file system, which underpins the vast majority of Caddy deployments, stores mod times with millisecond precision, which we consider precise enough to qualify as a strong validator."_

[`file-changes.d`][x-changes] rewrites a file 20,000 times with other content of the same length and reads the status after each write, as a server does that answers between two saves. It counts the changes the status does not show:

| Compared                          | `tmpfs` | ZFS    |
| --------------------------------- | ------- | ------ |
| Size, mtime in seconds            | 20,000  | 19,999 |
| Size, mtime in nanoseconds        | 0       | 19,907 |
| Size, mtime and ctime, both in ns | 0       | 19,907 |
| Smallest step between two times   | 1.1 µs  | 1.0 ms |

The kernel's own document explains the difference: time stamps come from a clock ["updated every jiffy, so any change that happens within that jiffy will end up with the same timestamp"][lnx-mg]. Since 6.13, ext4, [XFS][lnx-xfs], Btrfs and `tmpfs` take a fine stamp when the old one has been read. ZFS does not, nor do these file systems on the event loop's oldest supported kernel, 6.1. FAT stores write times in steps of [two seconds][ms-fat].

Two more cases need care:

- **A time put back.** `cp -p`, `tar` and `rsync -t` restore the old mtime on new content. The change time still differs (same program), and Linux lets [no program set it][lnx-ctime].
- **A time that means nothing.** Everything in a Nix store has mtime 1. Caddy treats [0 and 1 as no time][ca-useful], because two builds of a page would otherwise carry the same one.

**Consequence.** Build the tag from size, mtime, ctime, inode and content coding, and mark it strong. Send neither `ETag` nor `Last-Modified` while the change time is less than 3 seconds old: by then any later write gets another stamp on every file system above. The price is a full answer, not a 304, for a file saved a moment ago. Omit `Last-Modified` for mtime 0 and 1, and for a time in the future, which [must not be sent][r9110-lm]. Two cases stay outside the guarantee: writes through a memory mapping, and a network file system whose server has another clock.

### Order

[§13.2.2][r9110-order] fixes one order: `If-Match`, else `If-Unmodified-Since`; then `If-None-Match`, else `If-Modified-Since`; then `Range` with `If-Range`. [§13.2.1][r9110-when] puts all of them after everything that would have failed anyway: method, authorization, not found, redirect. Go's [`checkPreconditions`][go-pre] is the model to port. SWS decides 304 [before opening the file][sws-meta]. We gain nothing from that: a check beneath the root needs the open, and the open is most of the 2.4 µs.

---

## Ranges

A range header is a small request for a lot of work. Apache's byte-range filter was brought down in 2011 with [overlapping ranges][CVE-2011-3192], nginx leaked memory through [an integer overflow][CVE-2017-7529] in 2017, actix-files panicked on [an empty header][GHSA-gcqf-3g44-vc9p], and Go added its limit of 200 ranges only in October 2026, after [CVE-2026-78667][GO-2026-6609]. The common defence is to ignore the header when the ranges add up to more than the file. h2o explains why a count is needed as well ([`file.c#L624-L627`][h2-ranges]):

> _"Otherwise, a short header like `bytes=0-,0-,0-,...` would yield as many copies of the file, and one like `bytes=0-0,2-2,4-4,...` would yield as many parts each carrying the multipart framing."_

A server [may ignore `Range` altogether][r9110-range]. The rules that follow from the text:

| Request                                                             | Answer                                                          |
| ------------------------------------------------------------------- | --------------------------------------------------------------- |
| `GET`, one valid range that starts inside the file                  | 206 with `Content-Range`; the end is cut to the size            |
| One valid range, starting at or after the end, or `bytes=-0`        | 416 with `Content-Range: bytes */SIZE`                          |
| More than one range, a unit other than `bytes`, or a syntax error   | 200, the whole file                                             |
| Any method but `GET`; an empty file; `If-Range` that does not match | 200, `Range` ignored                                            |
| `If-Range` with a date                                              | Matches only if equal to `Last-Modified`; weak tags never match |

`multipart/byteranges` is therefore not in the first version. No survey entry needs it, SWS serves one range only, and leaving it out removes the generator, the boundary, the counting rules and the [head-room arithmetic][ng-sum] around them.

---

## Which bytes, and what they are called

**Sidecars** (`app.js.br` beside `app.js`). The variant is another file with another size, tag and possibly target:

- It must pass the same check as the original. SWS validated `app.js` and opened `app.js.gz` unchecked, so a link there [led out of the root][GHSA-cg27-w6jh-934r]. h2o sized the name's buffer for `.gz` and [wrote past it][GHSA-8628-6j2f-ppm9] with `.zstd`.
- Its own length goes into `Content-Length`. SWS once used the original's, and [cut off][sws-721] variants larger than it.
- It is stale if its original was rebuilt without it. None of the servers read compares the two. We should serve a sidecar only if its mtime is not older.
- The tag must differ between codings, [as the RFC's note demands][r9110-etag-note]. The inode takes care of that.

**`Vary: Accept-Encoding`** belongs on every answer whose bytes could have been encoded, [the plain one][ca-vary] and the 304 included. nginx leaves it [to a directive that is off][ng-core-vary]; simple-http-server never sends it. A cache inside the server has the same duty: SWS kept compressed bytes under the plain name and [served them to everyone][GHSA-67fg-g42f-773c].

**Parsing `Accept-Encoding`** means weights, `*`, `identity;q=0` and the empty value ([§12.5.3][r9110-ae]). npm `http-server` compares whole tokens, so [`gzip;q=1.0` gets no gzip, and a client that offers only `deflate` does][nhs-ae].

**On-the-fly compression** gives up the length, ranges and a stable tag, costs CPU per request, and has its own failure on [answers without a body][GHSA-4q2p-cw9r-mwxm]. [Security](./security.md#side-channels) already concludes that a server must not compress by default. Leave it out.

**Content types** come from the extension. Go [reads 512 bytes and guesses][go-sniff] when the extension is unknown; Caddy [turns that off][ca-sniff]. Send `application/octet-stream` for an unknown extension, `X-Content-Type-Options: nosniff` always, and `; charset=utf-8` on text types, as [SWS does][sws-charset]. npm `http-server` finds the charset by [reading the whole file synchronously][nhs-charset] first. With `nosniff`, a missing table row for `.mjs` or `.wasm` breaks a page, so the table is part of the tests.

**Caching.** With no `Cache-Control`, a cache may [invent a lifetime][r9111-heur], typically a tenth of the file's age. The long defaults in the survey are worse: a year for every `.js`, hashed name or not, cannot be revoked. `no-cache` keeps the copy and asks each time, and the 304 is cheap.

**Directory without a slash.** Redirect with a relative reference, `./name/`, and the query. An absolute path that starts with two slashes names another host: [Python][CVE-2021-28861], [Caddy][GHSA-qpm3-vr34-h8w8] and [ecstatic][GHSA-9q64-mpxx-87fg] each published an open redirect here. Use 302: a browser remembers a 301 for `localhost:8080` when another project is served there. A file with a slash behind it is 404, as in [Python][py-slash] and Caddy.

**Listings** need two escapers, percent-encoding for the link and HTML for the text. SWS had [neither][GHSA-rwfq-v4hq-h7fg]. Start every link with `./`, so that no file name reads as a scheme. Limit the entries, as Caddy does [at 10,000][ca-limit]; Go reads [the whole directory][go-list]. Omit whatever a request would refuse.

---

## Sending

[Kernel I/O](./kernel-io.md#splice-and-sendfile) and [the kTLS section of TLS](./tls.md#kernel-tls-and-io-uring) settle the mechanisms: read into a registered buffer and send it in one write with the head; use a blocking `sendfile` on the pool for large files later. This page adds four points.

**Cold pages.** h2o's documentation warns that its reads [block the loop](./h2o.md) on a cache miss. SWS reads on the loop and [moves a stream to the pool][sws-slow] for 8 to 64 chunks once a read takes longer than 500 µs. That heuristic exists for want of an asynchronous read. On Linux the ring provides one; the pool serves macOS and Windows, and there the hand-over is paid on every chunk.

**A file that shrinks.** The length is already promised. Never pad and never reuse the connection: close HTTP/1.1, reset the stream on HTTP/2 and HTTP/3. A growing file is cut at the promised length.

**A file rewritten while it is sent.** The client gets a mixture under a strong tag. We saw no check for this in the send paths read. One more `fstat` before the last buffer goes out detects it; if the change time moved, abort as above. A small file read in a single call needs none.

**No cache of files or descriptors.** nginx's `open_file_cache` is [off by default][ng-core-ofc], and h2o's lives for [one turn of the loop][h2-cache]. It would save 2.5 µs per request and brings back staleness, descriptor limits and the SWS advisory above. When descriptors run out, answer 503, as [h2o][h2-emfile] and [Caddy][ca-503] do.

---

## Published failures

| Weakness                                                     | Where                                                                            | Rule for us                                                          |
| ------------------------------------------------------------ | -------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| Links lead out of the root                                   | SWS [CVE-2025-67487][GHSA-459f-x8vq-xjjm]                                        | One open, beneath the root                                           |
| A side path skips the check: sidecar, Markdown twin, archive | SWS [1][GHSA-cg27-w6jh-934r], [2][GHSA-4wf2-76p9-xrmx], [3][GHSA-3p6p-6r38-h33v] | One function opens files; it takes the root handle, not a path       |
| A missing root became the working directory                  | [actix-files][GHSA-8v2v-wjwg-vx6r]                                               | Open the root before listening; fail if that fails                   |
| Link race in an upload                                       | miniserve [CVE-2025-67124][GHSA-mxc8-4jqf-368q]                                  | Read only                                                            |
| A path as large as the header, on the stack                  | h2o [CVE-2026-44453][CVE-2026-44453]                                             | 4 KiB limit on the decoded path                                      |
| A flag with another flag's bit switched listings on          | [h2o][GHSA-rf8h-2r8j-5vwm]                                                       | Named booleans                                                       |
| Password on the command line, and compared with `strcmp`     | darkhttpd [CVE-2024-23770][CVE-2024-23770], [CVE-2024-23771][CVE-2024-23771]     | Credentials from a file; constant time                               |
| An unknown user is answered faster                           | SWS [CVE-2026-27480][GHSA-qhp6-635j-x7r2]                                        | Always verify against some hash                                      |
| A user name with a line break forges a log line              | dufs [CVE-2026-162580][CVE-2026-162580]                                          | Escape every logged field                                            |
| HSTS sent over plain HTTP by default                         | [SWS][GHSA-m369-45p8-pg8r]                                                       | Never send it for a development server                               |
| Idle and stalled connections never closed                    | [SWS][GHSA-2fch-9x9r-mxmv]                                                       | [The library's deadlines](./security.md#limits-and-defaults) stay on |
| A modification time far in the future crashed the server     | darkhttpd [CVE-2020-25691][CVE-2020-25691]                                       | Range-check before formatting a date                                 |

---

## Proposal

### First version

- `GET` and `HEAD`; anything else 405 with `Allow`.
- Index file, listing in HTML and, on `Accept: application/json`, in JSON.
- `ETag`, `Last-Modified`, the full precondition order, one range.
- Sidecars for `zstd`, `br` and `gzip`, by option.
- Single-page fallback, by option.
- HTTP/1.1 and HTTP/2; TLS from files or with a throwaway certificate.
- Access log, graceful stop.

**Left out, with the reason:**

| Feature                                                    | Reason                                                                                                                                           |
| ---------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| Upload, delete, WebDAV, archives                           | Every write path needs its own access model; miniserve and dufs exist                                                                            |
| Compression on the fly, multipart ranges, descriptor cache | Shown above; none is needed to be correct                                                                                                        |
| HTTP/3                                                     | An option of the same handler once the library serves it; nothing here depends on the version                                                    |
| Basic authentication                                       | Second step, with TLS and a credentials file; without TLS it only looks like protection                                                          |
| QR code, opening a browser, clipboard                      | Conveniences. `serve` writes to the clipboard [without being asked][serve-clip]                                                                  |
| Proxy, rewrite rules, custom headers, configuration file   | The territory of nginx and Caddy. A rule that matches paths can disagree with the open: [Caddy][GHSA-qrp7-cvwr-j2c6], [SWS][GHSA-g9v4-w3mr-5x24] |

### Command line

One command, in the form of [`apps/fsx`][sp-fsx]:

```d
@(Command("http-server", shortDescription: "Serve a directory over HTTP, on this machine only by default."))
struct HttpServer
{
    @(Argument("root", description: "The directory to serve; the current one when absent.", optional: true))
    string root;

    @(Option("p|port", description: "The port; 0 lets the system choose. By default 8080 or the next free one.",
        placeholder: "N"))
    string port;

    @(Option("b|bind", description: "An address to listen on, or all; repeatable. By default 127.0.0.1 and ::1.",
        placeholder: "ADDRESS"))
    string[] bind;

    @(Option("allowed-host", description: "A host name requests may carry besides the bound addresses; repeatable.",
        placeholder: "NAME"))
    string[] allowedHosts;

    @(Option("symlinks", description: "Follow links that stay beneath the root (inside), or none.",
        placeholder: "POLICY", allowedValues: ["inside", "none"]))
    string symlinks = "inside";

    @(Option("hidden", description: "Serve and list names that start with a dot."))
    bool hidden;

    @(Option("no-listing", description: "Answer 404 for a directory without an index file."))
    bool noListing;

    @(Option("spa", description: "Answer a missing path whose last name has no dot with /index.html."))
    bool spa;

    @(Option("precompressed", description: "Serve FILE.zst, FILE.br or FILE.gz where the client accepts it."))
    bool precompressed;

    @(Option("max-age", description: "Seconds a client may reuse a file without asking; 0 sends no-cache.",
        placeholder: "SECONDS"))
    uint maxAge;

    @(Option("cors", description: "Let pages of any origin read the files."))
    bool cors;

    @(Option("tls-cert", description: "A PEM file with the certificate chain; needs --tls-key.", placeholder: "PATH"))
    string tlsCert;

    @(Option("tls-key", description: "A PEM file with the private key.", placeholder: "PATH"))
    string tlsKey;

    @(Option("tls-self-signed", description: "Create a certificate for this run and print its fingerprint."))
    bool tlsSelfSigned;

    @(Option("q|quiet", description: "Print errors only."))
    bool quiet;
}
```

As in `fsx`, a usage error exits with 2. The URLs go to standard output, one per line, and so does the log.

### Defaults and their reasons

| Default                                                                    | Reason                                                                                                                                                                                                                                                             |
| -------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Loopback only                                                              | All eight command-line servers publish the working directory to the network. Sharing should be a decision: `--bind all`                                                                                                                                            |
| `Host` must be `localhost`, a bound address or an allowed name; else 421   | A web page can point its own name at 127.0.0.1 and read the answers as same-origin. npm `http-server` has [an option for it][nhs-hosts], off by default. With `--bind all` the machine's addresses count as bound                                                  |
| No root given and no terminal: refuse to start                             | miniserve's rule: a service with a forgotten path would [serve whatever directory it started in][mini-noroot]                                                                                                                                                      |
| Links: `inside`                                                            | Links within a tree are common; targets outside are what the advisories are about. An absolute target is refused even if it points inside, as `RESOLVE_BENEATH` defines it. `fsx` has [`--link-root`][sp-fsx] as the model for `/nix/store`, when someone needs it |
| Dot names: 404, except `/.well-known/`                                     | `.git` and `.env` in a project root. The exception is a [registered prefix][r8615]. 404 and not 403, so that the answer [does not confirm the name][dark-404]                                                                                                      |
| A segment with `~`: exact match against the parent's listing               | Closes 8.3 aliases on every system without refusing `notes~1.txt`, SWS's method                                                                                                                                                                                    |
| Not a regular file: 404, opened without blocking                           | A FIFO would hang the open; the VFS already has `regularOnly`                                                                                                                                                                                                      |
| Listing on                                                                 | It is what the command is run for, it reaches only this machine by default, and it shows only what can be fetched                                                                                                                                                  |
| `no-cache`, `nosniff`                                                      | Above                                                                                                                                                                                                                                                              |
| A given port that is taken: exit 1; the default one: try the next ones     | `serve` moves to [a random port][serve-port] even when one was asked for, and scripts then talk to another program                                                                                                                                                 |
| `--tls-self-signed`: P-256, `localhost` and the bound addresses, in memory | None of the eight creates a certificate. Browsers speak HTTP/2 [only over TLS][h2faq], so this is also how to test it. `http://localhost` is already [potentially trustworthy][w3c-trust], so most web features need no TLS                                        |
| Stop: on `SIGINT` or `SIGTERM`, finish running answers for 10 s            | [Graceful shutdown](./concepts.md#graceful-shutdown); a second signal ends at once                                                                                                                                                                                 |
| Log: time, client, method, target, status, bytes, duration                 | The target as received, still percent-encoded and with control bytes escaped: a decoded one can hold a line break                                                                                                                                                  |

### The library's share and the app's

| `sparkles:http` file handler                                                       | `apps/http-server`                                   |
| ---------------------------------------------------------------------------------- | ---------------------------------------------------- |
| Target to names: split, decode, refuse; dot rule, `~` rule, symlink policy         | Options, usage errors, printed URLs                  |
| Open beneath a root handle; one function, used for index files and sidecars too    | Opening the root path, and again when it is replaced |
| Validators, preconditions, one range, 304, 206, 412, 416                           | `Host` check, port search                            |
| Sidecar choice, `Accept-Encoding`, `Vary`, content-type table                      | Certificate creation                                 |
| Sending: buffer sizes, shrink and rewrite checks                                   | Access log format                                    |
| Directory redirect; a hook that receives the open directory when there is no index | Listing in HTML and JSON                             |
| `Cache-Control` as a parameter                                                     | Signals and exit status                              |

The preconditions, the range parser, the `Accept-Encoding` parser and the split of a target are pure functions over strings and a status, testable without a file. An application's own handler can use them for generated content, as `http.ServeContent` allows in Go.

The handler holds the root as a value it can swap. At most once per second, while requests arrive, the app compares the device and inode of the root path with the held ones and swaps when they differ. That also covers a deployment that moves a `current` link and leaves the old tree in place, where no lookup ever fails. [`file-changes.d`][x-changes] shows the failure this repairs.

---

## Claims that do not hold

- _"A nanosecond mtime makes a strong `ETag`."_ Not on ZFS, and not on Linux before 6.13 in general; see the table above.
- _"Checking the path string protects the root."_ It stops `..`. It does not stop links, and Caddy's comment says so.
- _"A malformed `Range` must be answered with 416."_ [§14.2][r9110-range] allows ignoring it. 416 is for a valid range outside the file.
- _"`openat2` is a cost one pays for safety."_ No measurable cost here, and one system call less than checking first.

## Not verified

- `actix-files`, which answers miniserve's requests, was not read; its row says so.
- No server was run. Behaviour is read from source at the pinned commits, defaults included.
- Nothing was measured on macOS, Windows, ext4 or XFS, nor with a cold name cache. For ext4 and XFS we rely on the kernel's document and source.
- DNS rebinding against a loopback server is described from the mechanism; no browser was tested. Browsers are also introducing their own checks on local network access.
- Whether a client in use depends on multipart ranges. PDF viewers are often named; we found no measurement.
- Whether HFS+ aliases a dot name in ways other than case.

<!-- References -->

[CVE-2010-2263]: https://www.cve.org/CVERecord?id=CVE-2010-2263
[CVE-2011-3192]: https://www.cve.org/CVERecord?id=CVE-2011-3192
[CVE-2011-4963]: https://www.cve.org/CVERecord?id=CVE-2011-4963
[CVE-2017-7529]: https://www.cve.org/CVERecord?id=CVE-2017-7529
[CVE-2020-25691]: https://www.cve.org/CVERecord?id=CVE-2020-25691
[CVE-2021-28861]: https://www.cve.org/CVERecord?id=CVE-2021-28861
[CVE-2024-23770]: https://www.cve.org/CVERecord?id=CVE-2024-23770
[CVE-2024-23771]: https://www.cve.org/CVERecord?id=CVE-2024-23771
[CVE-2026-162580]: https://www.cve.org/CVERecord?id=CVE-2026-162580
[CVE-2026-44453]: https://www.cve.org/CVERecord?id=CVE-2026-44453
[GHSA-2fch-9x9r-mxmv]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-2fch-9x9r-mxmv
[GHSA-3p6p-6r38-h33v]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-3p6p-6r38-h33v
[GHSA-459f-x8vq-xjjm]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-459f-x8vq-xjjm
[GHSA-4q2p-cw9r-mwxm]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-4q2p-cw9r-mwxm
[GHSA-4wf2-76p9-xrmx]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-4wf2-76p9-xrmx
[GHSA-67fg-g42f-773c]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-67fg-g42f-773c
[GHSA-686g-3xr3-x4x6]: https://github.com/advisories/GHSA-686g-3xr3-x4x6
[GHSA-6j8m-4pp3-m5v9]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-6j8m-4pp3-m5v9
[GHSA-8628-6j2f-ppm9]: https://github.com/h2o/h2o/security/advisories/GHSA-8628-6j2f-ppm9
[GHSA-8v2v-wjwg-vx6r]: https://github.com/advisories/GHSA-8v2v-wjwg-vx6r
[GHSA-8v4j-7jgf-5rg9]: https://github.com/advisories/GHSA-8v4j-7jgf-5rg9
[GHSA-9q64-mpxx-87fg]: https://github.com/advisories/GHSA-9q64-mpxx-87fg
[GHSA-cg27-w6jh-934r]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-cg27-w6jh-934r
[GHSA-g9v4-w3mr-5x24]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-g9v4-w3mr-5x24
[GHSA-gcqf-3g44-vc9p]: https://github.com/advisories/GHSA-gcqf-3g44-vc9p
[GHSA-j8px-rmrx-76h9]: https://github.com/advisories/GHSA-j8px-rmrx-76h9
[GHSA-m369-45p8-pg8r]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-m369-45p8-pg8r
[GHSA-mxc8-4jqf-368q]: https://github.com/advisories/GHSA-mxc8-4jqf-368q
[GHSA-qhp6-635j-x7r2]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-qhp6-635j-x7r2
[GHSA-qpm3-vr34-h8w8]: https://github.com/advisories/GHSA-qpm3-vr34-h8w8
[GHSA-qrp7-cvwr-j2c6]: https://github.com/advisories/GHSA-qrp7-cvwr-j2c6
[GHSA-qrqq-9c63-xfrg]: https://github.com/advisories/GHSA-qrqq-9c63-xfrg
[GHSA-rf8h-2r8j-5vwm]: https://github.com/h2o/h2o/security/advisories/GHSA-rf8h-2r8j-5vwm
[GHSA-rwfq-v4hq-h7fg]: https://github.com/static-web-server/static-web-server/security/advisories/GHSA-rwfq-v4hq-h7fg
[GO-2022-1143]: https://pkg.go.dev/vuln/GO-2022-1143
[GO-2026-6609]: https://pkg.go.dev/vuln/GO-2026-6609
[RUSTSEC-2026-0443]: https://rustsec.org/advisories/RUSTSEC-2026-0443.html
[ca-503]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/staticfiles.go#L660-L668
[ca-enc]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/command.go#L105-L123
[ca-etag]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/staticfiles.go#L833-L861
[ca-limit]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/browse.go#L80-L83
[ca-listen]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/command.go#L177-L184
[ca-root]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/staticfiles.go#L112-L115
[ca-sniff]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/staticfiles.go#L583-L591
[ca-useful]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/staticfiles.go#L825-L831
[ca-vary]: https://github.com/caddyserver/caddy/blob/924e3b48b230200990ddb96c48912d2a6cff21b9/modules/caddyhttp/fileserver/staticfiles.go#L469-L474
[dark-404]: https://github.com/emikulic/darkhttpd/blob/71dd1e983d6b18b0d4cd6f80d07b7bb1e24c5df1/darkhttpd.c#L2358-L2367
[dark-dflt]: https://github.com/emikulic/darkhttpd/blob/71dd1e983d6b18b0d4cd6f80d07b7bb1e24c5df1/darkhttpd.c#L950-L958
[dark-dot]: https://github.com/emikulic/darkhttpd/blob/71dd1e983d6b18b0d4cd6f80d07b7bb1e24c5df1/darkhttpd.c#L1000-L1001
[dark-range]: https://github.com/emikulic/darkhttpd/blob/71dd1e983d6b18b0d4cd6f80d07b7bb1e24c5df1/darkhttpd.c#L1854-L1858
[dufs-addrs]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/cli/settings.rs#L432-L443
[dufs-cc]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/server/precondition.rs#L46-L60
[dufs-etag]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/server/precondition.rs#L4-L28
[dufs-exact]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/server/path.rs#L289-L339
[dufs-guard]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/server/path.rs#L103-L129
[dufs-ifrange]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/server/precondition.rs#L62-L75
[dufs-max]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/utils/range.rs#L1-L6
[dufs-resolve]: https://github.com/sigoden/dufs/blob/1ce82daa0d290b61adce93d89c353797dfd7314c/src/server/path.rs#L250-L274
[go-dir]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L31-L44
[go-ifrange]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L602-L614
[go-list]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L141-L162
[go-max]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L1022-L1060
[go-pre]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L648-L679
[go-sniff]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L286-L303
[go-sum]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L341-L347
[go-unit]: https://github.com/golang/go/blob/b51e97ec82b330e7e006e7bb08d73aac56bcda35/src/net/http/fs.go#L1047-L1050
[h2-cache]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/filecache.c#L83-L137
[h2-cond]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/file.c#L762-L803
[h2-emfile]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/file.c#L971-L972
[h2-etag]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/common/filecache.c#L163-L170
[h2-ranges]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/file.c#L624-L627
[h2-variants]: https://github.com/h2o/h2o/blob/52a347613224200d184b8272815bc5fa8cdd5878/lib/handler/file.c#L335-L357
[h2faq]: https://http2.github.io/faq/#does-http2-require-encryption
[kio]: ./kernel-io.md
[lnx-ctime]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/filesystems/multigrain-ts.rst#L38-L41
[lnx-mg]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/Documentation/filesystems/multigrain-ts.rst#L7-L31
[lnx-xfs]: https://github.com/torvalds/linux/blob/7d0a66e4bb9081d75c82ec4957c50034cb0ea449/fs/xfs/xfs_super.c#L2307
[mini-comp]: https://github.com/svenstaro/miniserve/blob/5a3544d0b4c6d69ba0c41254a555517aff96ebbb/src/args.rs#L344-L355
[mini-filter]: https://github.com/svenstaro/miniserve/blob/5a3544d0b4c6d69ba0c41254a555517aff96ebbb/src/main.rs#L407-L428
[mini-ifaces]: https://github.com/svenstaro/miniserve/blob/5a3544d0b4c6d69ba0c41254a555517aff96ebbb/src/config.rs#L211-L218
[mini-links]: https://github.com/svenstaro/miniserve/blob/5a3544d0b4c6d69ba0c41254a555517aff96ebbb/src/args.rs#L163-L165
[mini-noroot]: https://github.com/svenstaro/miniserve/blob/5a3544d0b4c6d69ba0c41254a555517aff96ebbb/src/main.rs#L158-L165
[ms-fat]: https://learn.microsoft.com/en-us/windows/win32/sysinfo/file-times
[ng-conf]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/conf/nginx.conf#L35-L37
[ng-core-dflt]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L4098-L4099
[ng-core-ofc]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L4055-L4056
[ng-core-vary]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L4071
[ng-etag]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/ngx_http_core_module.c#L1746-L1781
[ng-gz-off]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_gzip_static_module.c#L312-L313
[ng-ifrange]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_range_filter_module.c#L179-L216
[ng-sum]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/http/modules/ngx_http_range_filter_module.c#L406-L421
[ng-win32]: https://github.com/nginx/nginx/blob/bf52e2adfa3120b2fcc7dea2fdddd851103249f1/src/os/win32/ngx_files.c#L1031-L1198
[nhs-3600]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/http-server.js#L64-L71
[nhs-ae]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/core/index.js#L43-L62
[nhs-charset]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/core/index.js#L234-L246
[nhs-dflt]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/bin/http-server#L26-L35
[nhs-etag]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/core/etag.js#L3-L9
[nhs-host]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/bin/http-server#L96-L98
[nhs-hosts]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/http-server.js#L124-L139
[nhs-opts]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/core/opts.js#L38-L61
[nhs-range]: https://github.com/http-party/http-server/blob/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b/lib/core/index.js#L265-L301
[py-bind]: https://github.com/python/cpython/blob/c38c3775840e3dbed94833dc4021fb494ff922f9/Lib/http/server.py#L1089-L1094
[py-slash]: https://github.com/python/cpython/blob/c38c3775840e3dbed94833dc4021fb494ff922f9/Lib/http/server.py#L814-L821
[r-caddy]: https://github.com/caddyserver/caddy/tree/924e3b48b230200990ddb96c48912d2a6cff21b9
[r-dark]: https://github.com/emikulic/darkhttpd/tree/71dd1e983d6b18b0d4cd6f80d07b7bb1e24c5df1
[r-dufs]: https://github.com/sigoden/dufs/tree/1ce82daa0d290b61adce93d89c353797dfd7314c
[r-go]: https://github.com/golang/go/tree/b51e97ec82b330e7e006e7bb08d73aac56bcda35
[r-h2o]: https://github.com/h2o/h2o/tree/52a347613224200d184b8272815bc5fa8cdd5878
[r-mini]: https://github.com/svenstaro/miniserve/tree/5a3544d0b4c6d69ba0c41254a555517aff96ebbb
[r-nginx]: https://github.com/nginx/nginx/tree/bf52e2adfa3120b2fcc7dea2fdddd851103249f1
[r-nhs]: https://github.com/http-party/http-server/tree/0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b
[r-py]: https://github.com/python/cpython/tree/c38c3775840e3dbed94833dc4021fb494ff922f9
[r-serve]: https://github.com/vercel/serve/tree/fdb65e3ab49518711d5f6019e30c0e2f0bb7aebe
[r-sh]: https://github.com/vercel/serve-handler/tree/d81f135fe20209f15b7fbdb06734b2afe4f2d1ae
[r-shs]: https://github.com/TheWaWaR/simple-http-server/tree/114d00e975184b9bd18ffb75fe026c251ff59dde
[r-sws]: https://github.com/static-web-server/static-web-server/tree/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02
[r8615]: https://www.rfc-editor.org/rfc/rfc8615
[r9110]: https://www.rfc-editor.org/rfc/rfc9110
[r9110-304]: https://www.rfc-editor.org/rfc/rfc9110#section-15.4.5
[r9110-ae]: https://www.rfc-editor.org/rfc/rfc9110#section-12.5.3
[r9110-etag-note]: https://www.rfc-editor.org/rfc/rfc9110#section-8.8.3.3
[r9110-inm]: https://www.rfc-editor.org/rfc/rfc9110#section-13.1.2
[r9110-lm]: https://www.rfc-editor.org/rfc/rfc9110#section-8.8.2.1
[r9110-names]: https://www.rfc-editor.org/rfc/rfc9110#section-17.3
[r9110-order]: https://www.rfc-editor.org/rfc/rfc9110#section-13.2.2
[r9110-range]: https://www.rfc-editor.org/rfc/rfc9110#section-14.2
[r9110-weak]: https://www.rfc-editor.org/rfc/rfc9110#section-8.8.1
[r9110-when]: https://www.rfc-editor.org/rfc/rfc9110#section-13.2.1
[r9111]: https://www.rfc-editor.org/rfc/rfc9111
[r9111-heur]: https://www.rfc-editor.org/rfc/rfc9111#section-4.2.2
[sec]: ./security.md
[serve-clip]: https://github.com/vercel/serve/blob/fdb65e3ab49518711d5f6019e30c0e2f0bb7aebe/source/main.ts#L129-L134
[serve-listen]: https://github.com/vercel/serve/blob/fdb65e3ab49518711d5f6019e30c0e2f0bb7aebe/source/utilities/server.ts#L186-L191
[serve-port]: https://github.com/vercel/serve/blob/fdb65e3ab49518711d5f6019e30c0e2f0bb7aebe/source/utilities/server.ts#L166-L179
[sh-opt]: https://github.com/vercel/serve-handler/blob/d81f135fe20209f15b7fbdb06734b2afe4f2d1ae/README.md
[sh-hide]: https://github.com/vercel/serve-handler/blob/d81f135fe20209f15b7fbdb06734b2afe4f2d1ae/src/index.js#L330-L334
[sh-range]: https://github.com/vercel/serve-handler/blob/d81f135fe20209f15b7fbdb06734b2afe4f2d1ae/src/index.js#L725-L742
[sh-sha]: https://github.com/vercel/serve-handler/blob/d81f135fe20209f15b7fbdb06734b2afe4f2d1ae/src/index.js#L24-L36
[shs-304]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/handlers.rs#L863-L879
[shs-cc]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/handlers.rs#L921-L925
[shs-comp]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/handlers.rs#L967-L987
[shs-etag]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/handlers.rs#L1242-L1248
[shs-ifrange]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/handlers.rs#L1213-L1220
[shs-ip]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/config.rs#L148-L164
[shs-range]: https://github.com/TheWaWaR/simple-http-server/blob/114d00e975184b9bd18ffb75fe026c251ff59dde/src/handlers.rs#L1120-L1125
[sp-checkname]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/base/src/sparkles/base/vfs/names.d#L21-L55
[sp-dv6]: ../../specs/base/vfs/decisions.md#dv6-single-name-operations-one-multi-name-entry-point
[sp-fsx]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/apps/fsx/src/cli.d#L31-L64
[sp-openat2]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon-sys/src/sparkles/event_horizon/sys/vfs.d#L632-L644
[sp-openfile]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/base/src/sparkles/base/vfs/handles.d#L260-L283
[sp-read]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/base/src/sparkles/base/vfs/handles.d#L654-L662
[sp-ringvfs]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/vfs.d#L90-L93
[sp-signals]: https://github.com/PetarKirov/sparkles/blob/64eedfcde24b5b8d1ca72808f6a1b2758e138241/libs/event-horizon/src/sparkles/event_horizon/signals.d#L11
[spt]: ../safe-path-traversal/index.md
[spt-cmp]: ../safe-path-traversal/comparison.md
[sws-721]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/static_files/resolve.rs#L111-L119
[sws-alias]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/static_files/security.rs#L159-L165
[sws-canon]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/static_files/security.rs#L35-L66
[sws-cc]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/control_headers.rs#L21-L32
[sws-charset]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/text_charset.rs#L20-L40
[sws-comp]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/settings/cli.rs#L399-L410
[sws-etag]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/etag.rs#L22-L35
[sws-hidden]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/static_files/security.rs#L166-L177
[sws-host]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/settings/cli.rs#L35-L51
[sws-links]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/settings/cli.rs#L738-L748
[sws-listing]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/settings/cli.rs#L490-L501
[sws-meta]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/response/mod.rs#L81-L91
[sws-range]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/response/range.rs#L15-L31
[sws-sanitize]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/fs/path.rs#L252-L300
[sws-slow]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/fs/stream.rs#L18-L33
[sws-static]: https://github.com/static-web-server/static-web-server/blob/25b7d3018c1a4c65bf5aebc18213bf991ec9bb02/src/settings/cli.rs#L475-L486
[w3c-trust]: https://w3c.github.io/webappsec-secure-contexts/#is-origin-trustworthy
[x-changes]: ./static-experiments/file-changes.d
[x-open]: ./static-experiments/open-cost.d
