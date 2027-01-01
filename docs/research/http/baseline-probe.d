#!/usr/bin/env dub
/+ dub.sdl:
    name "http_baseline_probe"
    dependency "sparkles:http-legacy" path="../../.."
    platforms "linux"
    targetPath "build"
    dflags "-preview=in"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What does the request parser `sparkles:http` ships today do with the inputs
 * that request smuggling is made of?
 *
 * Every case is one request head, fed to `parseRequest` in a single call, and
 * the verdict that RFC 9112 or RFC 9110 asks for. The program compares the two
 * and prints one line per case:
 *
 *   ok   the parser decided as the RFC asks;
 *   GAP  it accepted what must or should be refused, framed the body with the
 *        wrong length, or asked for more bytes although the head has ended.
 *
 * It documents the state of the parser, so a gap is a result and not an error:
 * the exit status is always 0. The first four cases are ordinary requests,
 * without which a parser that refuses everything would pass.
 *
 * Companion to docs/research/http/conformance-suites.md § "The parser alone".
 *
 * Run with: `./docs/research/http/baseline-probe.d`
 */
module http_baseline_probe;

import std.algorithm.iteration : map;
import std.algorithm.searching : any, findSplitAfter, maxElement, startsWith;
import std.array : appender, array;
import std.conv : text;
import std.format : formattedWrite;
import std.stdio : writefln, writeln;

import sparkles.http_legacy.message : ParseResult, ParseStatus, parseRequest, Request;

/// What the RFC leaves a server free to do with an input.
enum Want
{
    accept,   /// process it, with a body of `length` bytes
    reject,   /// refuse it
    clean,    /// refuse it, or neutralise the offending bytes first
    chunked,  /// process it with chunked framing and no other
    noBody,   /// refuse it, or process it with chunked framing and then close
    decide,   /// accept or refuse, but do not wait for more
}

/// How strongly the RFC asks for it.
enum Level : string
{
    must = "MUST",
    should = "SHOULD",
    may = "MAY",
}

struct Case
{
    string name;
    string raw;
    Want want;
    Level level;
    string rule;
    size_t length; /// the body length expected when the input is accepted
}

enum startLine = "GET / HTTP/1.1\r\n";
enum getHead = startLine ~ "Host: h\r\n";
enum postHead = "POST / HTTP/1.1\r\nHost: h\r\n";
enum end = "\r\n\r\n";

immutable Case[] cases = [
    // Ordinary requests.
    Case("control-get", getHead ~ "Accept: */*" ~ end, Want.accept, Level.must, "9112 3"),
    Case("control-post", postHead ~ "Content-Length: 5" ~ end ~ "hello", Want.accept, Level.must, "9112 6.2", 5),
    Case("control-pipelined", getHead ~ "\r\n" ~ getHead ~ "\r\n", Want.accept, Level.must, "9112 9.3.2"),
    Case("control-zero-prefix", postHead ~ "Content-Length: 010" ~ end, Want.accept, Level.must, "9110 8.6", 10),

    // Transfer-Encoding.
    Case("te-chunked", postHead ~ "Transfer-Encoding: chunked" ~ end, Want.chunked, Level.must, "9112 6.1"),
    Case("te-list", postHead ~ "Transfer-Encoding: gzip, chunked" ~ end, Want.noBody, Level.must, "9112 6.3"),
    Case("te-and-cl", postHead ~ "Content-Length: 5\r\nTransfer-Encoding: chunked" ~ end, Want.noBody, Level.must, "9112 6.3"),
    Case("te-not-final", postHead ~ "Transfer-Encoding: chunked, gzip" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("te-unknown", postHead ~ "Transfer-Encoding: xchunked" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("te-twice", postHead ~ "Transfer-Encoding: chunked\r\nTransfer-Encoding: identity" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("te-http10", "POST / HTTP/1.0\r\nTransfer-Encoding: chunked" ~ end, Want.noBody, Level.must, "9112 6.1"),
    Case("te-vertical-tab", postHead ~ "Transfer-Encoding: \x0Bchunked" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("te-line-split", postHead ~ "Transfer-\r\nEncoding: chunked" ~ end, Want.reject, Level.should, "9112 2.2"),

    // Content-Length.
    Case("cl-list-same", postHead ~ "Content-Length: 5, 5" ~ end, Want.accept, Level.may, "9112 6.3", 5),
    Case("cl-twice-differ", postHead ~ "Content-Length: 5\r\nContent-Length: 6" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-list-differ", postHead ~ "Content-Length: 5, 6" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-plus", postHead ~ "Content-Length: +5" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-minus", postHead ~ "Content-Length: -5" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-underscore", postHead ~ "Content-Length: 1_0" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-hex", postHead ~ "Content-Length: 0x10" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-trailing", postHead ~ "Content-Length: 5abc" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-empty", postHead ~ "Content-Length: " ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-word", postHead ~ "Content-Length: five" ~ end, Want.reject, Level.must, "9112 6.3"),
    Case("cl-overflow", postHead ~ "Content-Length: 18446744073709551621" ~ end, Want.reject, Level.must, "9110 8.6"),

    // Field lines.
    Case("name-space-colon", postHead ~ "Content-Length : 5" ~ end, Want.reject, Level.must, "9112 5.1"),
    Case("name-tab-colon", postHead ~ "Transfer-Encoding\t: chunked" ~ end, Want.reject, Level.must, "9112 5.1"),
    Case("name-space-inside", getHead ~ "X Y: z" ~ end, Want.reject, Level.should, "9112 2.2"),
    Case("name-empty", getHead ~ ": x" ~ end, Want.reject, Level.should, "9112 2.2"),
    Case("name-nul", getHead ~ "X\0Y: z" ~ end, Want.reject, Level.should, "9112 2.2"),
    Case("name-non-ascii", getHead ~ "X\xC3\xA9: z" ~ end, Want.reject, Level.should, "9112 2.2"),
    Case("no-colon", getHead ~ "Broken" ~ end, Want.reject, Level.should, "9112 2.2"),
    Case("value-nul", getHead ~ "X: a\0b" ~ end, Want.clean, Level.must, "9110 5.5"),
    Case("value-bare-cr", getHead ~ "X: a\rb" ~ end, Want.clean, Level.must, "9112 2.2"),
    Case("value-bare-lf", getHead ~ "X: a\nTransfer-Encoding: chunked" ~ end, Want.clean, Level.must, "9110 5.5"),
    Case("fold", postHead ~ "X: a\r\n Content-Length: 5" ~ end, Want.clean, Level.must, "9112 5.2"),
    Case("space-first-line", startLine ~ " Host: h\r\nHost: h" ~ end, Want.clean, Level.must, "9112 2.2"),

    // Host.
    Case("host-missing", startLine ~ "Accept: */*" ~ end, Want.reject, Level.must, "9112 3.2"),
    Case("host-twice", getHead ~ "Host: i" ~ end, Want.reject, Level.must, "9112 3.2"),
    Case("host-invalid", startLine ~ "Host: a b/c" ~ end, Want.reject, Level.must, "9112 3.2"),

    // Request line.
    Case("method-non-token", "G@T / HTTP/1.1\r\nHost: h" ~ end, Want.reject, Level.should, "9112 2.2"),
    Case("target-extra-space", "GET /a b HTTP/1.1\r\nHost: h" ~ end, Want.reject, Level.should, "9112 3.2"),
    Case("target-control", "GET /\x01 HTTP/1.1\r\nHost: h" ~ end, Want.reject, Level.should, "9112 3.2"),
    Case("version-long", "GET / HTTP/1.32\r\nHost: h" ~ end, Want.reject, Level.should, "9112 2.3"),
    Case("version-case", "GET / http/1.1\r\nHost: h" ~ end, Want.reject, Level.should, "9112 2.3"),
    Case("version-junk", "GET / FTP/1.1\r\nHost: h" ~ end, Want.reject, Level.should, "9112 2.3"),
    Case("line-bare-lf", "GET / HTTP/1.1\nHost: h\n\n", Want.decide, Level.may, "9112 2.2"),
    Case("empty-line-first", "\r\n" ~ getHead ~ "\r\n", Want.accept, Level.should, "9112 2.2"),

    // Connection.
    Case("connection-lookalike", getHead ~ "Connection: not-close" ~ end, Want.accept, Level.should, "9112 9.3"),
];

/// Does any stored name or value still hold bytes that may not be passed on?
bool holdsControl(in Request request)
    => request.headers[0 .. request.headerCount]
        .any!(h => (cast(const(ubyte)[]) h.name).any!isForbidden
            || (cast(const(ubyte)[]) h.value).any!isForbidden
            || h.name.startsWith(" ") || h.name.startsWith("\t"));

bool isForbidden(ubyte b) @safe pure nothrow @nogc => b == '\r' || b == '\n' || b == 0;

/// The parser has no notion of a transfer coding, so accepting a message that
/// has one always means framing it by `Content-Length`, or as empty.
bool conforms(in Case c, in ParseResult r)
{
    const accepted = r.status == ParseStatus.complete;
    const refused = r.status == ParseStatus.badRequest || r.status == ParseStatus.tooManyHeaders;
    final switch (c.want)
    {
        case Want.accept: return accepted && r.request.contentLength == c.length
            && (c.name != "connection-lookalike" || r.request.keepAlive);
        case Want.reject: return refused;
        case Want.clean: return refused || (accepted && !r.request.holdsControl);
        case Want.chunked: return false;
        case Want.noBody: return refused;
        case Want.decide: return accepted || refused;
    }
}

string describe(in ParseResult r)
{
    final switch (r.status)
    {
        case ParseStatus.complete:
            return text("accept, body ", r.request.contentLength, r.request.keepAlive ? "" : ", close");
        case ParseStatus.incomplete: return "wait for more";
        case ParseStatus.badRequest: return "reject";
        case ParseStatus.tooManyHeaders: return "reject (count)";
    }
}

string describe(in Case c)
{
    final switch (c.want)
    {
        case Want.accept: return text("accept, body ", c.length);
        case Want.reject: return "reject";
        case Want.clean: return "reject or repair";
        case Want.chunked: return "accept, chunked";
        case Want.noBody: return "reject, or chunked + close";
        case Want.decide: return "accept or reject";
    }
}

/// The part of the input that makes the case, with its control bytes escaped.
string excerpt(string raw)
{
    auto rest = raw;
    foreach (prefix; [postHead, getHead, startLine])
        if (rest.startsWith(prefix) && rest.length > prefix.length + 2)
        {
            rest = rest[prefix.length .. $];
            break;
        }
    if (auto split = rest.findSplitAfter(end))
        rest = split[0][0 .. $ - end.length];

    auto w = appender!string;
    foreach (ubyte b; cast(immutable(ubyte)[]) rest)
        switch (b)
        {
            case '\r': w ~= `\r`; break;
            case '\n': w ~= `\n`; break;
            case '\t': w ~= `\t`; break;
            default:
                if (b < 0x20 || b > 0x7E)
                    w.formattedWrite!`\x%02X`(b);
                else
                    w ~= cast(char) b;
        }
    return w[];
}

void main()
{
    const shown = cases.map!(c => c.raw.excerpt).array;
    const nameWidth = cases.map!(c => c.name.length).maxElement;
    const shownWidth = shown.map!(s => s.length).maxElement;

    enum row = "%-4s %-*s  %-*s  %-20s  %-26s  %-6s  %s";
    writefln!row("", nameWidth, "case", shownWidth, "input (rest of the head omitted)",
        "sparkles:http", "RFC", "level", "RFC, section");

    size_t[Level] gaps, total;
    foreach (i, ref c; cases)
    {
        const r = parseRequest(c.raw);
        const ok = c.conforms(r);
        total[c.level]++;
        if (!ok)
            gaps[c.level]++;
        writefln!row(ok ? "ok" : "GAP", nameWidth, c.name, shownWidth, shown[i],
            r.describe, c.describe, cast(string) c.level, c.rule);
    }

    writeln;
    foreach (level; [Level.must, Level.should, Level.may])
        writefln!"%-6s  %2s gaps in %2s cases"(cast(string) level,
            gaps.get(level, 0), total.get(level, 0));
}
