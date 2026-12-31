---
status: accepted
owner: apps/http-server
reviewed: 2026-12-31
---

# `http-server` — Specification

## Abstract

`http-server` serves a directory over HTTP from the command line. Run without
options in a project, it makes the files of that directory available to a browser on
the same machine and to nobody else. Options are needed to share with the network,
show hidden files, or send the headers that some browser features require. It is a
tool for development and quick sharing, built on the Sparkles HTTP server.

## Introduction

Showing a directory in a browser takes one command in most ecosystems, and those
commands share a history of surprises. All eight tools in the
[research](../../research/http/static-files.md) publish the directory to the whole
network by default. Some pick another port than the one they were given, and one
copies its address to the clipboard. A web page can also reach a server on the same
machine by making its own domain name resolve to `127.0.0.1` (DNS rebinding), and a
server that does not check the name answers it.

This program starts from the opposite defaults and prints the addresses it listens on.
Its share of the work is small: options, addresses, the check of the `Host` header,
HTTPS with a given or a temporary certificate, the listing, the log and the end of the
process. Everything about files is the [library's handler](../http/files.md),
everything about connections the [library's server](../http/server.md).

It is not a production web server. It has no configuration file, no rewriting, no
proxying, no uploads and no passwords; a tool that accepts uploads needs a model of
who may write what, and that is another program. The
[research](../../research/http/static-files.md#proposal) lists what comparable tools
offer and why each part was left out.

Section 1 has the options, section 2 what happens at the start and the end, section 3
which requests are answered, section 4 the listing and the log. Section 5 names the
checks and section 6 the decisions. Delivery is slice S7 of the [HTTP
plan](../http/PLAN.md).

## 1. Command line

`http-server [OPTIONS] [ROOT]`

| Option                              | Meaning                                                                                             | Default                     |
| ----------------------------------- | --------------------------------------------------------------------------------------------------- | --------------------------- |
| `ROOT`                              | the directory                                                                                       | the current one             |
| `-p`, `--port N`                    | the port; 0 lets the system choose                                                                  | 8080, or the next free port |
| `-b`, `--bind ADDRESS`              | an address, or `all`; repeatable                                                                    | `127.0.0.1` and `::1`       |
| `--allowed-host NAME`               | a further host name that requests may carry; repeatable                                             | none                        |
| `--symlinks inside\|none`           | follow links that stay beneath the root, or none                                                    | `inside`                    |
| `--hidden`                          | serve and list names that begin with a dot                                                          | off                         |
| `--no-listing`                      | answer 404 for a directory without an index file                                                    | off                         |
| `--spa`                             | answer a missing path whose last name has no dot with `/index.html`                                 | off                         |
| `--precompressed`                   | serve `FILE.zst`, `FILE.br` or `FILE.gz` to clients that accept it                                  | off                         |
| `--max-age SECONDS`                 | how long a browser may reuse a file without asking                                                  | ask every time              |
| `--cors`                            | let pages of other origins read the files                                                           | off                         |
| `--isolate`                         | send the headers for cross-origin isolation, which `SharedArrayBuffer` and WebAssembly threads need | off                         |
| `--tls-cert PATH`, `--tls-key PATH` | serve HTTPS with this certificate                                                                   | off                         |
| `--tls-self-signed`                 | serve HTTPS with a certificate made for this run                                                    | off                         |
| `--open`                            | open the first address in the browser                                                               | off                         |
| `-q`, `--quiet`                     | print errors only                                                                                   | off                         |

<a id="hsa1-usage"></a>
**HSA1: Usage.** An invalid option, a combination without meaning and a root that is
not a readable directory **must** end the program with status 2 before anything
listens.

## 2. Start and end

<a id="hsa2-local"></a>
**HSA2: Local by default.** Without `--bind` the program **must** be reachable only
from the machine itself. `--bind all` listens on every address of both families.

<a id="hsa3-port"></a>
**HSA3: Port.** A port given on the command line **must** be used or the program ends
with status 1. Without one, it tries 8080 and then the following ports up to 8179.
All addresses use the same port.

<a id="hsa4-root"></a>
**HSA4: Forgotten root.** Without `ROOT`, and with standard input that is not a
terminal, the program **must** refuse to start.

_Rationale:_ A service whose path was forgotten would serve whatever directory it was
started in.

<a id="hsa5-announce"></a>
**HSA5: Announcement.** After it listens, the program **must** print each address as a
URL on standard output, one per line, before any other line. With `--bind all` it
prints the machine's addresses and says that the network can read the directory.

<a id="hsa6-end"></a>
**HSA6: End.** An interrupt or termination signal **must** start a
[shutdown](../http/server.md#hv13-shutdown) with 10 s of grace, and a second one end
the program at once. The status is 0 after an orderly end.

<a id="hsa7-replaced-root"></a>
**HSA7: Replaced root.** When the root path leads to another directory than before, the
program **must** serve that one to requests that arrive more than 1 s later.

_Rationale:_ A build tool that deletes and recreates its output directory would
otherwise leave the server with a directory that no longer exists.

<a id="hsa8-self-signed"></a>
**HSA8: Certificate for one run.** `--tls-self-signed` **must** create a key and a
certificate in memory for `localhost`, the bound addresses and the allowed hosts, valid
for 7 days, print the certificate's SHA-256 fingerprint, and write neither to disk.

## 3. Requests

<a id="hsa9-host"></a>
**HSA9: Host check.** A request whose host is not `localhost`, a name under
`.localhost`, an address the program is bound to, or an allowed host **must** get 421
and no content. With `--bind all`, every address of the machine counts as bound. The
port is not compared.

_Rationale:_ A web page can make its own name resolve to `127.0.0.1` and then read the
answers as its own.

<a id="hsa10-spa"></a>
**HSA10: Single-page fallback.** With `--spa`, a `GET` or `HEAD` that would be 404
because nothing has that name, and whose last name has no dot, **must** get the root's
`index.html` with status 200. Refusals under
[HF1](../http/files.md#hf1-names) to HF5 stay 404.

<a id="hsa11-headers"></a>
**HSA11: Browser headers.** `--cors` **must** add `Access-Control-Allow-Origin: *` and
answer preflight requests for `GET` and `HEAD`. `--isolate` **must** add
`Cross-Origin-Opener-Policy: same-origin` and
`Cross-Origin-Embedder-Policy: require-corp`. Neither sends anything that allows
credentials.

## 4. Listing and log

<a id="hsa12-listing"></a>
**HSA12: Listing.** A directory without an index file **must** be shown as an HTML page
with name, size and time of each entry, directories first, sorted by name, and sortable
by each column through the query. With `Accept: application/json` it is a JSON array. It
contains only entries that a request would be answered for, at most 10,000, and says so
when there are more.

<a id="hsa13-escaping"></a>
**HSA13: Escaping.** In the listing every link **must** begin with `./` and be
percent-encoded, and every text be escaped for HTML. The page contains no script and has
a content security policy that forbids any.

<a id="hsa14-log"></a>
**HSA14: Log.** For each request the program **must** write one line with time, peer,
method, target, status, bytes and duration. The target is written as received, with
bytes outside 0x21 to 0x7E and backslashes escaped.

## 5. Verification

The checks start the program itself on a free port with a temporary directory, and
speak to it with a socket, with `curl` and with the Sparkles client. A browser is used
by hand once per release for HSA8, HSA11 and HSA12.

| Requirement    | Check that falsifies it                                                                                                                                                                                           | Status      | Evidence |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- | -------- |
| HSA1, HSA4     | table of command lines with status and message; nothing listens                                                                                                                                                   | not started | —        |
| HSA2, HSA3     | the listening sockets of the process as the system reports them; a taken port, given and not given                                                                                                                | not started | —        |
| HSA5, HSA6     | the first line can be fetched; a slow download finishes after one signal and breaks after two                                                                                                                     | not started | —        |
| HSA7           | the directory is deleted and recreated; a link to it is changed                                                                                                                                                   | not started | —        |
| HSA8           | `curl` with the printed fingerprint succeeds, and without it fails; the directory and the temporary directory have no new file                                                                                    | not started | —        |
| HSA9           | table of hosts, among them a foreign name, `127.1`, a name with a trailing dot, none, and two; the answer to a refused one has no byte of a file                                                                  | not started | —        |
| HSA10, HSA11   | table of paths, methods and headers                                                                                                                                                                               | not started | —        |
| HSA12 to HSA14 | a tree with names such as `<img src=x>`, `javascript:a`, `a b`, `ü`, a line feed, a hidden file and a link to outside; the page is parsed by an HTML parser, every link is fetched, and the log has one line each | not started | —        |

## 6. Decisions

**HSA-D1: Loopback and a host check together (accepted).** Binding to loopback keeps
other machines out, the host check keeps other web pages out. Neither replaces the
other.

**HSA-D2: The listing is on (accepted).** It is what the command is run for, it reaches
only this machine by default, and shows only what can be fetched.

**HSA-D3: Later, not now (accepted).** Uploads, passwords, redirects, a base path and
HTTP/3 are left out of the first version. Passwords would need HTTPS and a file for
credentials to mean anything.
