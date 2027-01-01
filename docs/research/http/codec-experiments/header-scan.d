#!/usr/bin/env dub
/+ dub.sdl:
    name "http_header_scan"
    dependency "sparkles:http-legacy" path="../../../.."
    platforms "linux"
    targetPath "build"
    dflags "-preview=in"
    libs "dl"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
    buildType "checked-native" {
        buildOptions "optimize" "inline" "debugInfo"
        dflags "-mcpu=native" "-O3" platform="ldc"
    }
+/
/**
 * What does the scanning technique buy an HTTP/1.1 head parser?
 *
 * One strict parser (`parseHead`) is instantiated over five scanners that
 * answer the same three questions ("where does this token / target / field
 * value end?"): a byte-class table, SWAR words, SSE2, AVX2, and 64-byte AVX2
 * block bitmaps. They are compared with the parser `sparkles:http` ships today
 * and with picohttpparser, compiled from the clone under `$REPOS` with the
 * system C compiler and loaded with `dlopen`.
 *
 * Correctness comes first. Before anything is timed the program checks, with
 * every input placed against a guard page:
 *
 *   1. every variant yields the same spans, and the same spans as picohttpparser;
 *   2. every proper prefix is reported incomplete;
 *   3. for every (position, byte value) single-byte mutation, all five variants
 *      agree, and none accepts what picohttpparser rejects, status codes from
 *      600 up excepted.
 *
 * Then: ns per head, the cost of a head that arrives in small pieces, and the
 * cost of a system call and of a loopback send + recv for scale.
 *
 * Companion to docs/research/http/http1-parsing.md § "Measured".
 *
 * Run with: `dub run --single --compiler=ldc2 -b checked header-scan.d`
 *       or: `dub run --single --compiler=ldc2 -b checked-native header-scan.d`
 *
 * Prints a `SKIP:` line and continues without the C comparison when
 * `$REPOS/c/picohttpparser` or a C compiler is missing; prints `SKIP:` and exits
 * 0 when not built by LDC for x86-64 or when the CPU has no AVX2.
 */
module http_header_scan;

import core.bitop : bsf;
import core.time : MonoTime;
import std.algorithm : canFind, min, sort;
import std.stdio : writefln, writeln;

version (LDC)
    version (X86_64)
        version = Supported;

version (Supported)
{
import core.cpuid : avx2;
import core.simd : byte16, byte32, ubyte16, ubyte32;
import ldc.attributes : target;
import ldc.gccbuiltins_x86 : __builtin_ia32_pmovmskb128, __builtin_ia32_pmovmskb256, __builtin_ia32_pshufb256;

nothrow @nogc:

// ─── The parser: one grammar, a pluggable scanner ────────────────────────────

struct Span
{
    uint off, len;
}

struct Field
{
    Span name, value;
}

struct Head
{
    Span method, target, reason;
    ushort status;
    ubyte minor;
    uint count;
}

/// Positive results are the head's length in bytes.
enum int malformed = -1, incomplete = -2;

/// Strict RFC 9112 head: CRLF only, no obs-fold, no whitespace before the
/// colon, one SP between start-line elements, HTTP/1.0 or HTTP/1.1.
pragma(inline, true)
int parseHead(bool isRequest, Scan)(ref Scan scan, const(ubyte)* d, uint n, ref Head h, Field[] fields)
{
    uint i;

    int crlf(uint at) => at + 1 < n ? (d[at] == '\r' && d[at + 1] == '\n' ? 1 : malformed)
        : at < n && d[at] != '\r' ? malformed : incomplete;

    int versionAt(uint at)
    {
        static immutable ubyte[7] prefix = ['H', 'T', 'T', 'P', '/', '1', '.'];
        foreach (k, c; prefix)
        {
            if (at + k >= n)
                return incomplete;
            if (d[at + k] != c)
                return malformed;
        }
        if (at + 7 >= n)
            return incomplete;
        h.minor = cast(ubyte)(d[at + 7] - '0');
        return h.minor <= 1 ? 1 : malformed;
    }

    static if (isRequest)
    {
        i = scan.tokenEnd(0);
        if (i == n)
            return incomplete;
        if (i == 0 || d[i] != ' ')
            return malformed;
        h.method = Span(0, i);
        const t = ++i;
        i = scan.targetEnd(i);
        if (i == n)
            return incomplete;
        if (i == t || d[i] != ' ')
            return malformed;
        h.target = Span(t, i - t);
        i++;
        if (const r = versionAt(i))
            if (r < 0)
                return r;
        i += 8;
    }
    else
    {
        if (const r = versionAt(0))
            if (r < 0)
                return r;
        uint status;
        foreach (k; 8 .. 12)
        {
            if (k >= n)
                return incomplete;
            if (k == 8)
            {
                if (d[k] != ' ')
                    return malformed;
            }
            else
            {
                const digit = cast(uint) d[k] - '0';
                if (digit > 9)
                    return malformed;
                status = status * 10 + digit;
            }
        }
        if (status < 100)
            return malformed;
        h.status = cast(ushort) status;
        if (n == 12)
            return incomplete;
        // The SP is mandatory even when the reason phrase is empty (§4).
        if (d[12] != ' ')
            return malformed;
        i = scan.valueEnd(13);
        h.reason = Span(13, i - 13);
    }
    if (const r = crlf(i))
        if (r < 0)
            return r;
    i += 2;

    h.count = 0;
    for (;;)
    {
        if (i == n)
            return incomplete;
        if (d[i] == '\r')
        {
            const r = crlf(i);
            return r < 0 ? r : cast(int)(i + 2);
        }
        const nameAt = i;
        i = scan.tokenEnd(i);
        if (i == n)
            return incomplete;
        if (i == nameAt || d[i] != ':')
            return malformed;
        if (h.count == fields.length)
            return malformed;
        const nameLen = i - nameAt;
        i++;
        while (i < n && (d[i] == ' ' || d[i] == '\t'))
            i++;
        const valueAt = i;
        i = scan.valueEnd(i);
        if (const r = crlf(i))
            if (r < 0)
                return r;
        uint end = i;
        while (end > valueAt && (d[end - 1] == ' ' || d[end - 1] == '\t'))
            end--;
        fields[h.count++] = Field(Span(nameAt, nameLen), Span(valueAt, end - valueAt));
        i += 2;
    }
}

// ─── Byte classes ────────────────────────────────────────────────────────────

enum ubyte isToken = 1, isTarget = 2, isValue = 4;

immutable ubyte[256] classOf = () {
    ubyte[256] t;
    foreach (c; 0 .. 256)
    {
        const alnum = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
        if (alnum || "!#$%&'*+-.^_`|~".canFind(cast(char) c))
            t[c] |= isToken;
        if (c > 0x20 && c < 0x7F)
            t[c] |= isTarget;
        if (c == '\t' || (c >= 0x20 && c != 0x7F))
            t[c] |= isValue;
    }
    return t;
}();

pragma(inline, true)
uint tableEnd(ubyte cls)(const(ubyte)* d, uint i, uint n)
{
    while (i < n && (classOf[d[i]] & cls))
        i++;
    return i;
}

struct TableScan
{
    const(ubyte)* d;
    uint n;

nothrow @nogc pragma(inline, true):
    uint tokenEnd(uint i) => tableEnd!isToken(d, i, n);
    uint targetEnd(uint i) => tableEnd!isTarget(d, i, n);
    uint valueEnd(uint i) => tableEnd!isValue(d, i, n);
}

// ─── SWAR: 8 bytes in a general register, no target feature needed ───────────

enum ulong ones = 0x0101_0101_0101_0101, highs = ones << 7;

pragma(inline, true)
uint swarEnd(ubyte cls)(const(ubyte)* d, uint i, uint n)
{
    while (n - i >= 8)
    {
        const x = *cast(const(ulong)*)(d + i);
        const del = x ^ (ones * 0x7F);
        // `(x - k) & ~x & highs` marks bytes below k; only the lowest mark is
        // exact, which is the one we use.
        static if (cls == isValue)
            const bad = (((x - ones * 0x20) & ~x) | ((del - ones) & ~del)) & highs;
        else
            const bad = (((x - ones * 0x21) & ~x) | ((del - ones) & ~del) | x) & highs;
        if (!bad)
        {
            i += 8;
            continue;
        }
        i += bsf(bad) >> 3;
        if (!(classOf[d[i]] & cls))
            return i;
        i++; // HTAB inside a value
    }
    return tableEnd!cls(d, i, n);
}

struct SwarScan
{
    const(ubyte)* d;
    uint n;

nothrow @nogc pragma(inline, true):
    uint tokenEnd(uint i) => tableEnd!isToken(d, i, n);
    uint targetEnd(uint i) => swarEnd!isTarget(d, i, n);
    uint valueEnd(uint i) => swarEnd!isValue(d, i, n);
}

// ─── SSE2 and AVX2 range checks ──────────────────────────────────────────────

// `ldc.simd`'s helpers are not usable here: in an unoptimised build they stay
// calls to functions compiled without AVX, which return a 256-bit vector in two
// 128-bit registers where the AVX2 caller reads one, and the upper half is lost.
// Operators are not calls, and `pragma(inline, true)` holds at every level.

pragma(inline, true)
V loadUnaligned(V)(const(ubyte)* p)
{
    V value = void;
    *cast(ubyte[V.sizeof]*) &value = *cast(const(ubyte[V.sizeof])*) p;
    return value;
}

pragma(inline, true)
V badMask(ubyte cls, V)(V x)
{
    static if (cls == isValue)
        return (cast(V) (V(0x20) > x) & ~cast(V) (x == V(9)))
            | cast(V) (x == V(0x7F));
    else
        return cast(V) (V(0x21) > x) | cast(V) (x > V(0x7E));
}

@target("sse2") uint sse2End(ubyte cls)(const(ubyte)* d, uint i, uint n)
{
    for (; n - i >= 16; i += 16)
    {
        const m = cast(uint) __builtin_ia32_pmovmskb128(
            cast(byte16) badMask!cls(loadUnaligned!ubyte16(d + i)));
        if (m)
            return i + bsf(m);
    }
    return swarEnd!cls(d, i, n);
}

@target("avx2") uint avx2End(ubyte cls)(const(ubyte)* d, uint i, uint n)
{
    for (; n - i >= 32; i += 32)
    {
        const m = cast(uint) __builtin_ia32_pmovmskb256(
            cast(byte32) badMask!cls(loadUnaligned!ubyte32(d + i)));
        if (m)
            return i + bsf(m);
    }
    return swarEnd!cls(d, i, n);
}

struct Sse2Scan
{
    const(ubyte)* d;
    uint n;

nothrow @nogc pragma(inline, true):
    uint tokenEnd(uint i) => tableEnd!isToken(d, i, n);
    uint targetEnd(uint i) => sse2End!isTarget(d, i, n);
    uint valueEnd(uint i) => sse2End!isValue(d, i, n);
}

struct Avx2Scan
{
    const(ubyte)* d;
    uint n;

nothrow @nogc pragma(inline, true):
    uint tokenEnd(uint i) => tableEnd!isToken(d, i, n);
    uint targetEnd(uint i) => avx2End!isTarget(d, i, n);
    uint valueEnd(uint i) => avx2End!isValue(d, i, n);
}

// ─── 64-byte block bitmaps: classify once, then only shift and count ─────────

/// Bit `c >> 4` of `tokenNibbles[c & 15]` is set when `c` is a `tchar`.
immutable ubyte[32] tokenNibbles = () {
    ubyte[32] t;
    foreach (c; 0 .. 128)
        if (classOf[c] & isToken)
        {
            t[c & 15] |= 1 << (c >> 4);
            t[16 + (c & 15)] |= 1 << (c >> 4);
        }
    return t;
}();

immutable ubyte[32] highNibbleBit = [
    1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0,
];

@target("avx2") void classify64(const(ubyte)* p, ref ulong notToken, ref ulong notValue)
{
    const lowTable = loadUnaligned!ubyte32(tokenNibbles.ptr);
    const highTable = loadUnaligned!ubyte32(highNibbleBit.ptr);
    ulong nt, nv;
    static foreach (k; 0 .. 2)
    {{
        const x = loadUnaligned!ubyte32(p + 32 * k);
        const low = cast(ubyte32) __builtin_ia32_pshufb256(cast(byte32) lowTable, cast(byte32)(x & ubyte32(0x8F)));
        const high = cast(ubyte32) __builtin_ia32_pshufb256(cast(byte32) highTable, cast(byte32)((x >> 4) & ubyte32(0x0F)));
        const bad = (low & high) == ubyte32(0);
        nt |= cast(ulong) cast(uint) __builtin_ia32_pmovmskb256(cast(byte32) bad) << (32 * k);
        nv |= cast(ulong) cast(uint) __builtin_ia32_pmovmskb256(cast(byte32) badMask!isValue(x)) << (32 * k);
    }}
    notToken = nt;
    notValue = nv;
}

struct BlockScan
{
    const(ubyte)* d;
    uint n;
    uint base = uint.max;
    ulong notToken = void, notValue = void;

nothrow @nogc pragma(inline, true):
    void load(uint block)
    {
        if (block == base)
            return;
        base = block;
        if (n - block >= 64)
            classify64(d + block, notToken, notValue);
        else
            loadTail(block);
    }

    pragma(inline, false) void loadTail(uint block)
    {
        // NUL is in neither class, so the padding is its own sentinel.
        ubyte[64] tail = 0;
        tail[0 .. n - block] = d[block .. n];
        classify64(tail.ptr, notToken, notValue);
    }

    uint end(string mask)(uint i)
    {
        while (i < n)
        {
            load(i & ~63u);
            const m = mixin(mask) >> (i & 63);
            if (m)
                return min(i + bsf(m), n);
            i = (i & ~63u) + 64;
        }
        return n;
    }

    uint tokenEnd(uint i) => end!"notToken"(i);
    uint valueEnd(uint i) => end!"notValue"(i);
    uint targetEnd(uint i) => avx2End!isTarget(d, i, n);
}

// ─── Entry points ────────────────────────────────────────────────────────────

alias ParseFn = int function(const(ubyte)* d, uint n, ref Head h, Field[] fields);

int parseWith(Scan, bool isRequest)(const(ubyte)* d, uint n, ref Head h, Field[] fields)
{
    auto scan = Scan(d, n);
    return parseHead!isRequest(scan, d, n, h, fields);
}

// The wrapper carries the target attribute so that the scanner, which carries
// it too, can be inlined through `parseHead`.
@target("avx2") int parseAvx2(Scan, bool isRequest)(const(ubyte)* d, uint n, ref Head h, Field[] fields)
{
    auto scan = Scan(d, n);
    return parseHead!isRequest(scan, d, n, h, fields);
}

struct Variant
{
    string name;
    ParseFn[2] parse; /// response, request
}

immutable Variant[5] variants = [
    Variant("byte-class table", [&parseWith!(TableScan, false), &parseWith!(TableScan, true)]),
    Variant("SWAR, 8 B", [&parseWith!(SwarScan, false), &parseWith!(SwarScan, true)]),
    Variant("SSE2, 16 B", [&parseWith!(Sse2Scan, false), &parseWith!(Sse2Scan, true)]),
    Variant("AVX2, 32 B", [&parseAvx2!(Avx2Scan, false), &parseAvx2!(Avx2Scan, true)]),
    Variant("AVX2 block bitmap, 64 B", [&parseAvx2!(BlockScan, false), &parseAvx2!(BlockScan, true)]),
];

// ─── picohttpparser through dlopen ───────────────────────────────────────────

struct PhrHeader
{
    const(char)* name;
    size_t nameLen;
    const(char)* value;
    size_t valueLen;
}

alias PhrRequest = extern (C) int function(const(char)*, size_t, const(char)**, size_t*,
    const(char)**, size_t*, int*, PhrHeader*, size_t*, size_t) nothrow @nogc;
alias PhrResponse = extern (C) int function(const(char)*, size_t, int*, int*,
    const(char)**, size_t*, PhrHeader*, size_t*, size_t) nothrow @nogc;

struct Pico
{
    string name;
    PhrRequest request;
    PhrResponse response;

    int parse(bool isRequest, const(ubyte)* d, size_t n, ref Head h, Field[] fields, size_t lastLen = 0) const nothrow @nogc
    {
        PhrHeader[64] raw = void;
        size_t count = min(raw.length, fields.length);
        const base = cast(const(char)*) d;
        int minor;
        int r;
        if (isRequest)
        {
            const(char)* m, p;
            size_t ml, pl;
            r = request(base, n, &m, &ml, &p, &pl, &minor, raw.ptr, &count, lastLen);
            if (r > 0)
            {
                h.method = Span(cast(uint)(m - base), cast(uint) ml);
                h.target = Span(cast(uint)(p - base), cast(uint) pl);
            }
        }
        else
        {
            const(char)* m;
            size_t ml;
            int status;
            r = response(base, n, &minor, &status, &m, &ml, raw.ptr, &count, lastLen);
            if (r > 0)
            {
                h.status = cast(ushort) status;
                h.reason = Span(cast(uint)(m - base), cast(uint) ml);
            }
        }
        if (r <= 0)
            return r;
        h.minor = cast(ubyte) minor;
        h.count = cast(uint) count;
        foreach (k; 0 .. count)
            fields[k] = Field(Span(raw[k].name ? cast(uint)(raw[k].name - base) : 0, cast(uint) raw[k].nameLen),
                Span(cast(uint)(raw[k].value - base), cast(uint) raw[k].valueLen));
        return r;
    }

    /// The bare C call, for timing: no conversion to `Field`.
    int raw(bool isRequest, const(ubyte)* d, size_t n, size_t lastLen = 0) const nothrow @nogc
    {
        PhrHeader[64] headers = void;
        size_t count = headers.length;
        const(char)* a, b;
        size_t al, bl;
        int minor, status;
        return isRequest
            ? request(cast(const(char)*) d, n, &a, &al, &b, &bl, &minor, headers.ptr, &count, lastLen)
            : response(cast(const(char)*) d, n, &minor, &status, &a, &al, headers.ptr, &count, lastLen);
    }
}

// ─── Finding the end of the head in a growing buffer ─────────────────────────

/// Index just past CRLFCRLF, or 0. `from` is where the last call stopped.
size_t findHeadEnd(const(ubyte)* d, size_t n, size_t from)
{
    // The terminator may straddle the old end by up to three bytes.
    for (size_t i = from > 3 ? from - 3 : 0; i + 4 <= n; i++)
        if (d[i] == '\r' && d[i + 1] == '\n' && d[i + 2] == '\r' && d[i + 3] == '\n')
            return i + 4;
    return 0;
}

// ─── Timing ──────────────────────────────────────────────────────────────────

__gshared ulong sink;

/// Median nanoseconds per call over 31 samples of at least ~1 ms.
double medianNs(scope void delegate() nothrow @nogc op)
{
    size_t iters = 1;
    for (;; iters *= 2)
    {
        const t0 = MonoTime.currTime;
        foreach (_; 0 .. iters)
            op();
        if ((MonoTime.currTime - t0).total!"usecs" >= 1000)
            break;
    }
    double[31] samples = void;
    foreach (ref s; samples)
    {
        const t0 = MonoTime.currTime;
        foreach (_; 0 .. iters)
            op();
        s = cast(double)(MonoTime.currTime - t0).total!"nsecs" / iters;
    }
    foreach (i; 1 .. samples.length) // insertion sort: std's may throw
        for (size_t j = i; j && samples[j] < samples[j - 1]; j--)
        {
            const t = samples[j];
            samples[j] = samples[j - 1];
            samples[j - 1] = t;
        }
    return samples[$ / 2];
}

bool same(int r, in Head a, const(Field)[] fa, int s, in Head b, const(Field)[] fb)
    => r == s && (r <= 0 || (a.method == b.method && a.target == b.target && a.status == b.status
        && a.reason == b.reason && a.minor == b.minor && a.count == b.count
        && fa[0 .. a.count] == fb[0 .. b.count]));
} // version (Supported)

// ─── Inputs ──────────────────────────────────────────────────────────────────

struct Input
{
    string name;
    bool isRequest;
    string text;
}

immutable Input[4] inputs = [
    // Verbatim from picohttpparser's bench.c, so results compare with its own.
    Input("request, pico bench", true,
        "GET /wp-content/uploads/2010/03/hello-kitty-darth-vader-pink.jpg HTTP/1.1\r\n" ~
        "Host: www.kittyhell.com\r\n" ~
        "User-Agent: Mozilla/5.0 (Macintosh; U; Intel Mac OS X 10.6; ja-JP-mac; rv:1.9.2.3) Gecko/20100401 Firefox/3.6.3 " ~
        "Pathtraq/0.9\r\n" ~
        "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8\r\n" ~
        "Accept-Language: ja,en-us;q=0.7,en;q=0.3\r\n" ~
        "Accept-Encoding: gzip,deflate\r\n" ~
        "Accept-Charset: Shift_JIS,utf-8;q=0.7,*;q=0.7\r\n" ~
        "Keep-Alive: 115\r\n" ~
        "Connection: keep-alive\r\n" ~
        "Cookie: wp_ozh_wsa_visits=2; wp_ozh_wsa_visit_lasttime=xxxxxxxxxx; " ~
        "__utma=xxxxxxxxx.xxxxxxxxxx.xxxxxxxxxx.xxxxxxxxxx.xxxxxxxxxx.x; " ~
        "__utmz=xxxxxxxxx.xxxxxxxxxx.x.x.utmccn=(referral)|utmcsr=reader.livedoor.com|utmcct=/reader/|utmcmd=referral\r\n" ~
        "\r\n"),
    // The remaining three are synthetic, shaped like common responses.
    Input("response, small JSON API", false,
        "HTTP/1.1 200 OK\r\n" ~
        "Content-Type: application/json\r\n" ~
        "Content-Length: 1324\r\n" ~
        "Date: Wed, 30 Dec 2026 12:00:00 GMT\r\n" ~
        "Connection: keep-alive\r\n" ~
        "\r\n"),
    Input("response, CDN page", false,
        "HTTP/1.1 200 OK\r\n" ~
        "Date: Wed, 30 Dec 2026 12:00:00 GMT\r\n" ~
        "Content-Type: text/html; charset=utf-8\r\n" ~
        "Transfer-Encoding: chunked\r\n" ~
        "Connection: keep-alive\r\n" ~
        "Server: edge\r\n" ~
        "Cache-Control: public, max-age=60, stale-while-revalidate=600\r\n" ~
        "ETag: W/\"5f3c9a1b-1d4e2\"\r\n" ~
        "Last-Modified: Tue, 29 Dec 2026 23:41:07 GMT\r\n" ~
        "Vary: Accept-Encoding, Cookie\r\n" ~
        "Content-Encoding: gzip\r\n" ~
        "Strict-Transport-Security: max-age=31536000; includeSubDomains; preload\r\n" ~
        "X-Content-Type-Options: nosniff\r\n" ~
        "X-Frame-Options: DENY\r\n" ~
        "Referrer-Policy: strict-origin-when-cross-origin\r\n" ~
        "Set-Cookie: session=0123456789abcdef0123456789abcdef; Path=/; Secure; HttpOnly; SameSite=Lax\r\n" ~
        "X-Request-Id: 7f1c2a5e-93d4-4b0e-a1c6-5d2f8e7b9a30\r\n" ~
        "Age: 17\r\n" ~
        "Alt-Svc: h3=\":443\"; ma=86400\r\n" ~
        "\r\n"),
    Input("response, long CSP", false,
        "HTTP/1.1 200 OK\r\n" ~
        "Content-Type: text/html; charset=utf-8\r\n" ~
        "Content-Security-Policy: default-src 'none'; base-uri 'self'; child-src github.example/assets-cdn/worker/ gist.example/assets-cdn/worker/; " ~
        "connect-src 'self' uploads.example www.status.example collector.example raw.usercontent.example api.example cloud.assets.example " ~
        "production-repository-file-5c1aeb.s3.example production-upload-manifest-file-7fdce7.s3.example production-user-asset-6210df.s3.example " ~
        "rel.tunnels.api.example wss://*.rel.tunnels.api.example objects-origin.usercontent.example copilot-proxy.usercontent.example; " ~
        "font-src assets.example; form-action 'self' example gist.example copilot-workspace.example objects-origin.usercontent.example; " ~
        "frame-ancestors 'none'; frame-src viewscreen.usercontent.example notebooks.usercontent.example; img-src 'self' data: blob: assets.example " ~
        "media.example camo.usercontent.example identicons.example avatars.usercontent.example private-avatars.usercontent.example " ~
        "objects.usercontent.example release-assets.usercontent.example secured-user-images.usercontent.example/ user-images.usercontent.example/; " ~
        "manifest-src 'self'; media-src example user-images.usercontent.example/; script-src assets.example; style-src 'unsafe-inline' assets.example; " ~
        "upgrade-insecure-requests; worker-src github.example/assets-cdn/worker/ gist.example/assets-cdn/worker/\r\n" ~
        "Content-Length: 48213\r\n" ~
        "\r\n"),
];

int main()
{
    version (Supported)
    {
        if (!avx2)
        {
            writeln("SKIP: this CPU has no AVX2");
            return 0;
        }
        return run();
    }
    else
    {
        writeln("SKIP: needs LDC on x86-64");
        return 0;
    }
}

version (Supported):

/// Builds picohttpparser twice, without and with SSE4.2, and loads both.
Pico[] loadPico()
{
    import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_LOCAL, RTLD_NOW;
    import std.file : exists, mkdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, execute, thisProcessID;
    import std.string : toStringz;
    import std.conv : text;

    const source = buildPath(environment.get("REPOS", ""), "c/picohttpparser/picohttpparser.c");
    if (!source.exists)
    {
        writeln("SKIP: no $REPOS/c/picohttpparser, continuing without the C comparison");
        return null;
    }
    const cc = environment.get("CC", "cc");
    const dir = buildPath(tempDir, text("http-header-scan-", thisProcessID));
    dir.mkdirRecurse;
    scope (exit)
    {
        import std.file : rmdirRecurse;

        dir.rmdirRecurse; // the mapping outlives the file
    }
    Pico[] result;
    foreach (v; [["picohttpparser, -O3 (scalar)", "-O3"], ["picohttpparser, -O3 -msse4.2", "-O3 -msse4.2"]])
    {
        import std.array : split;

        const lib = buildPath(dir, text("pico", result.length, ".so"));
        const r = execute([cc] ~ v[1].split ~ ["-shared", "-fPIC", "-o", lib, source]);
        if (r.status != 0)
        {
            writeln("SKIP: ", cc, " failed, continuing without the C comparison: ", r.output);
            return null;
        }
        auto handle = dlopen(lib.toStringz, RTLD_NOW | RTLD_LOCAL);
        assert(handle, "dlopen failed");
        result ~= Pico(v[0], cast(PhrRequest) dlsym(handle, "phr_parse_request"),
            cast(PhrResponse) dlsym(handle, "phr_parse_response"));
        assert(result[$ - 1].request && result[$ - 1].response);
    }
    return result;
}

/// A copy of `text` whose last byte is the last byte of a mapped page.
ubyte[] againstGuardPage(string text)
{
    import core.sys.posix.sys.mman : MAP_ANON, MAP_PRIVATE, mmap, mprotect, PROT_NONE, PROT_READ, PROT_WRITE;

    enum page = 4096;
    const pages = (text.length + page - 1) / page;
    auto p = cast(ubyte*) mmap(null, (pages + 1) * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(cast(size_t) p != size_t.max);
    assert(mprotect(p + pages * page, page, PROT_NONE) == 0);
    auto s = p[pages * page - text.length .. pages * page];
    s[] = cast(const(ubyte)[]) text;
    return s;
}

void verify(const Pico[] picos)
{
    Head a, b;
    Field[64] fa, fb;
    size_t mutations, picoLax;
    size_t[4] lax;

    foreach (ref input; inputs)
    {
        auto d = againstGuardPage(input.text);
        const n = cast(uint) d.length;
        a = b = Head.init; // a request leaves the response fields alone, and vice versa
        const r = variants[0].parse[input.isRequest](d.ptr, n, a, fa[]);
        assert(r == n, input.name);
        foreach (ref v; variants[1 .. $])
            assert(same(r, a, fa[], v.parse[input.isRequest](d.ptr, n, b, fb[]), b, fb[]), v.name);
        foreach (ref p; picos)
        {
            b = Head.init;
            assert(same(r, a, fa[], p.parse(input.isRequest, d.ptr, n, b, fb[]), b, fb[]), p.name);
        }

        // Every proper prefix is incomplete. Shift so the end stays on the guard page.
        foreach (len; 0 .. n)
        {
            auto shifted = againstGuardPageView(d, len, input.text);
            foreach (ref v; variants)
                assert(v.parse[input.isRequest](shifted.ptr, len, b, fb[]) == incomplete, v.name);
            foreach (ref p; picos)
                assert(p.parse(input.isRequest, shifted.ptr, len, b, fb[]) == incomplete, p.name);
        }
        d[] = cast(const(ubyte)[]) input.text;

        foreach (at; 0 .. n)
        {
            const original = d[at];
            foreach (value; 0 .. 256)
            {
                d[at] = cast(ubyte) value;
                a = Head.init;
                const s = variants[0].parse[input.isRequest](d.ptr, n, a, fa[]);
                foreach (ref v; variants[1 .. $])
                {
                    b = Head.init;
                    assert(same(s, a, fa[], v.parse[input.isRequest](d.ptr, n, b, fb[]), b, fb[]), v.name);
                }
                if (picos.length)
                {
                    b = Head.init;
                    const p = picos[$ - 1].parse(input.isRequest, d.ptr, n, b, fb[]);
                    b = Head.init;
                    assert(picos[0].parse(input.isRequest, d.ptr, n, b, fb[]) == p);
                    // picohttpparser refuses 6xx to 9xx; RFC 9110 §15 has a client
                    // treat them as 5xx, so the strict parser passes them on.
                    assert(s <= 0 || p > 0 || a.status >= 600, "accepted what picohttpparser rejects");
                    if (p > 0 && s <= 0)
                    {
                        picoLax++;
                        lax[whyLax(d, b.target)]++;
                    }
                }
                mutations++;
            }
            d[at] = original;
        }
    }
    writefln("verified: %d variants agree on %d inputs, all their prefixes and %d single-byte mutations",
        variants.length, inputs.length, mutations);
    if (picos.length)
    {
        writefln("picohttpparser accepts %d mutations the strict grammar rejects: %d by a bare LF, "
                ~ "%d by obs-fold, %d by obs-text in the target, %d other", picoLax, lax[0], lax[1], lax[2], lax[3]);
    }
    writeln;
}

/// Why picohttpparser took a head the strict grammar refuses.
size_t whyLax(const(ubyte)[] d, Span target)
{
    foreach (k; 1 .. d.length)
        if (d[k] == '\n' && d[k - 1] != '\r')
            return 0;
    foreach (k; 2 .. d.length)
        if (d[k - 1] == '\n' && (d[k] == ' ' || d[k] == '\t'))
            return 1;
    foreach (c; d[target.off .. target.off + target.len])
        if (c >= 0x80)
            return 2;
    return 3;
}

ubyte[] againstGuardPageView(ubyte[] d, size_t len, string text)
{
    d[$ - len .. $] = cast(const(ubyte)[]) text[0 .. len];
    return d[$ - len .. $];
}

int run()
{
    import sparkles.http_legacy.message : ParseStatus, parseRequest;

    auto picos = loadPico();
    verify(picos);

    Head h;
    Field[64] fields;

    foreach (ref input; inputs)
    {
        const d = cast(const(ubyte)[]) input.text;
        const n = cast(uint) d.length;
        writefln("%s: %d bytes", input.name, n);
        void row(string name, double ns)
        {
            writefln("  %-32s %8.1f ns  %6.2f GB/s", name, ns, n / ns);
        }

        if (input.isRequest)
        {
            assert(parseRequest(input.text).status == ParseStatus.complete);
            row("sparkles:http today", medianNs(() { sink += parseRequest(input.text).request.headerBytes; }));
        }
        foreach (ref v; variants)
        {
            const fn = v.parse[input.isRequest];
            row(v.name, medianNs(() { sink += fn(d.ptr, n, h, fields[]); }));
        }
        foreach (ref p; picos)
            row(p.name, medianNs(() { sink += p.raw(input.isRequest, d.ptr, n); }));
    }
    writeln;

    drip(picos);
    systemCalls();
    return 0;
}

/// The whole cost of recognising one 8 KiB head that arrives in pieces.
void drip(const Pico[] picos)
{
    import std.array : appender;
    import std.format : format;

    auto text = appender("HTTP/1.1 200 OK\r\n");
    for (int k; text[].length < 8192 - 80; k++)
        text ~= format!"X-Field-%03d: %s\r\n"(k, "0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz"
            ~ "0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz");
    text ~= "\r\n";
    const d = cast(const(ubyte)[]) text[];
    Head h;
    Field[64] fields;
    const parse = variants[2].parse[0];
    assert(parse(d.ptr, cast(uint) d.length, h, fields[]) == d.length);

    writefln("a %d-byte head arriving in pieces: total microseconds until it is parsed", d.length);
    writefln("  %-12s %16s %16s %16s", "piece", "reparse (SSE2)", "rescan for end", "resume at end-3");
    foreach (piece; [1, 16, 128, 1448])
    {
        const reparse = medianNs(() {
            for (size_t have = piece;; have += piece)
            {
                const len = min(have, d.length);
                const r = parse(d.ptr, cast(uint) len, h, fields[]);
                if (r > 0)
                {
                    sink += r;
                    return;
                }
            }
        });
        double[2] scan;
        static foreach (resume; 0 .. 2)
            scan[resume] = medianNs(() {
                size_t seen;
                for (size_t have = piece;; have += piece)
                {
                    const len = min(have, d.length);
                    if (findHeadEnd(d.ptr, len, resume ? seen : 0))
                    {
                        sink += parse(d.ptr, cast(uint) len, h, fields[]);
                        return;
                    }
                    seen = len;
                }
            });
        writefln("  %-12d %16.1f %16.1f %16.1f", piece, reparse / 1e3, scan[0] / 1e3, scan[1] / 1e3);
    }
    writeln;
}

extern (C) long syscall(long number, ...) nothrow @nogc;

/// Scale: what the kernel charges for moving the same bytes.
void systemCalls()
{
    import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, IPPROTO_TCP, sockaddr_in;
    import core.sys.posix.arpa.inet : htonl;
    import core.sys.posix.sys.socket : accept, AF_INET, bind, connect, getsockname, listen, recv, send,
        SOCK_STREAM, sockaddr, socket, socklen_t;
    import core.sys.posix.unistd : close;

    enum SYS_getppid = 110;

    writeln("for scale");
    writefln("  %-32s %8.1f ns", "one trivial system call", medianNs(() { sink += syscall(SYS_getppid); }));

    const listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in address;
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(listener, cast(sockaddr*)&address, address.sizeof) == 0);
    assert(listen(listener, 1) == 0);
    socklen_t length = address.sizeof;
    assert(getsockname(listener, cast(sockaddr*)&address, &length) == 0);
    const client = socket(AF_INET, SOCK_STREAM, 0);
    assert(connect(client, cast(sockaddr*)&address, address.sizeof) == 0);
    const server = accept(listener, null, null);
    assert(server >= 0);
    ubyte[4096] buffer = void;
    const d = inputs[2].text;
    writefln("  %-32s %8.1f ns", "loopback TCP send + recv, 1 head", medianNs(() {
        const sent = send(client, d.ptr, d.length, 0);
        const got = recv(server, buffer.ptr, buffer.length, 0);
        assert(sent == d.length && got == d.length);
    }));
    close(client);
    close(server);
    close(listener);
}
