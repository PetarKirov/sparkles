#!/usr/bin/env dub
/+ dub.sdl:
    name "http_h3_qpack_cost"
    platforms "posix"
    targetPath "build"
    dflags "-preview=in"
    // pkg-config calls it libnghttp3; dub adds the prefix.
    libs "nghttp3"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What does an HTTP/3 endpoint pay for advertising a QPACK table capacity of 0,
 * and can nghttp3 serve as a differential oracle for a codec written in D?
 *
 * The program holds a QPACK encoder and decoder that use the static table and
 * Huffman coding only (RFC 9204 without a dynamic table). It
 *
 * $(LIST
 *   $(ITEM encodes every field section of the corpus and lets nghttp3 decode it;
 *     lets nghttp3 encode with capacity 0 and decodes that itself)
 *   $(ITEM gives our decoder 11 malformed sections that must be refused, and nghttp3
 *     the 9 of them that are longer than one octet)
 *   $(ITEM gives both decoders 300,000 mutated sections and demands the same
 *     verdict and the same fields)
 *   $(ITEM counts octets per section for several table capacities, with
 *     acknowledgements that arrive at once and ones that arrive eight sections
 *     late)
 * )
 *
 * The corpus is the QPACK interop set (`$REPOS/http-suites/qifs`, a clone of
 * qpackers/qifs) when present, and two synthetic sets that model a program which
 * asks a Nix binary cache for 298 `narinfo` files.
 *
 * Companion to docs/research/http/http3.md § "What capacity 0 costs".
 *
 * Run with: `ci run docs/research/http/h3-experiments/qpack-cost.d`
 */
module http_h3_qpack_cost;

import std.array : appender;
import std.format : format;
import std.random : Mt19937, uniform;
import std.stdio : writefln, writeln;

// ─── nghttp3, the part used here ─────────────────────────────────────────────

extern (C) @nogc nothrow
{
    struct nghttp3_mem;
    struct nghttp3_rcbuf;
    struct nghttp3_qpack_encoder;
    struct nghttp3_qpack_decoder;
    struct nghttp3_qpack_stream_context;
    struct nghttp3_vec { ubyte* base; size_t len; }
    struct nghttp3_buf { ubyte* begin, end, pos, last; }
    struct nghttp3_nv { const(ubyte)* name, value; size_t namelen, valuelen; ubyte flags; }
    struct nghttp3_qpack_nv { nghttp3_rcbuf* name, value; int token; ubyte flags; }
    struct nghttp3_info { int age; int version_num; const(char)* version_str; }

    const(nghttp3_info)* nghttp3_version(int);
    const(nghttp3_mem)* nghttp3_mem_default();
    void nghttp3_buf_free(nghttp3_buf*, const nghttp3_mem*);
    void nghttp3_rcbuf_decref(nghttp3_rcbuf*);
    nghttp3_vec nghttp3_rcbuf_get_buf(const nghttp3_rcbuf*);
    int nghttp3_qpack_encoder_new(nghttp3_qpack_encoder**, size_t, const nghttp3_mem*);
    void nghttp3_qpack_encoder_del(nghttp3_qpack_encoder*);
    int nghttp3_qpack_encoder_encode(nghttp3_qpack_encoder*, nghttp3_buf*, nghttp3_buf*,
        nghttp3_buf*, long, const nghttp3_nv*, size_t);
    ptrdiff_t nghttp3_qpack_encoder_read_decoder(nghttp3_qpack_encoder*, const ubyte*, size_t);
    void nghttp3_qpack_encoder_set_max_dtable_capacity(nghttp3_qpack_encoder*, size_t);
    void nghttp3_qpack_encoder_set_max_blocked_streams(nghttp3_qpack_encoder*, size_t);
    int nghttp3_qpack_decoder_new(nghttp3_qpack_decoder**, size_t, size_t, const nghttp3_mem*);
    void nghttp3_qpack_decoder_del(nghttp3_qpack_decoder*);
    int nghttp3_qpack_decoder_set_max_dtable_capacity(nghttp3_qpack_decoder*, size_t);
    ptrdiff_t nghttp3_qpack_decoder_read_encoder(nghttp3_qpack_decoder*, const ubyte*, size_t);
    int nghttp3_qpack_stream_context_new(nghttp3_qpack_stream_context**, long, const nghttp3_mem*);
    void nghttp3_qpack_stream_context_del(nghttp3_qpack_stream_context*);
    ptrdiff_t nghttp3_qpack_decoder_read_request(nghttp3_qpack_decoder*,
        nghttp3_qpack_stream_context*, nghttp3_qpack_nv*, ubyte*, const ubyte*, size_t, int);
    void nghttp3_qpack_decoder_write_decoder(nghttp3_qpack_decoder*, nghttp3_buf*);
    size_t nghttp3_qpack_decoder_get_decoder_streamlen2(const nghttp3_qpack_decoder*);
}

enum decodeEmit = 1, decodeFinal = 2, decodeBlocked = 4;

// ─── Static table (RFC 9204 Appendix A) and Huffman code (RFC 7541 Appendix B) ─

struct F
{
    string name, value;
}

immutable F[99] staticTable = [
    F(":authority", ""),
    F(":path", "/"),
    F("age", "0"),
    F("content-disposition", ""),
    F("content-length", "0"),
    F("cookie", ""),
    F("date", ""),
    F("etag", ""),
    F("if-modified-since", ""),
    F("if-none-match", ""),
    F("last-modified", ""),
    F("link", ""),
    F("location", ""),
    F("referer", ""),
    F("set-cookie", ""),
    F(":method", "CONNECT"),
    F(":method", "DELETE"),
    F(":method", "GET"),
    F(":method", "HEAD"),
    F(":method", "OPTIONS"),
    F(":method", "POST"),
    F(":method", "PUT"),
    F(":scheme", "http"),
    F(":scheme", "https"),
    F(":status", "103"),
    F(":status", "200"),
    F(":status", "304"),
    F(":status", "404"),
    F(":status", "503"),
    F("accept", "*/*"),
    F("accept", "application/dns-message"),
    F("accept-encoding", "gzip, deflate, br"),
    F("accept-ranges", "bytes"),
    F("access-control-allow-headers", "cache-control"),
    F("access-control-allow-headers", "content-type"),
    F("access-control-allow-origin", "*"),
    F("cache-control", "max-age=0"),
    F("cache-control", "max-age=2592000"),
    F("cache-control", "max-age=604800"),
    F("cache-control", "no-cache"),
    F("cache-control", "no-store"),
    F("cache-control", "public, max-age=31536000"),
    F("content-encoding", "br"),
    F("content-encoding", "gzip"),
    F("content-type", "application/dns-message"),
    F("content-type", "application/javascript"),
    F("content-type", "application/json"),
    F("content-type", "application/x-www-form-urlencoded"),
    F("content-type", "image/gif"),
    F("content-type", "image/jpeg"),
    F("content-type", "image/png"),
    F("content-type", "text/css"),
    F("content-type", "text/html; charset=utf-8"),
    F("content-type", "text/plain"),
    F("content-type", "text/plain;charset=utf-8"),
    F("range", "bytes=0-"),
    F("strict-transport-security", "max-age=31536000"),
    F("strict-transport-security", "max-age=31536000; includesubdomains"),
    F("strict-transport-security", "max-age=31536000; includesubdomains; preload"),
    F("vary", "accept-encoding"),
    F("vary", "origin"),
    F("x-content-type-options", "nosniff"),
    F("x-xss-protection", "1; mode=block"),
    F(":status", "100"),
    F(":status", "204"),
    F(":status", "206"),
    F(":status", "302"),
    F(":status", "400"),
    F(":status", "403"),
    F(":status", "421"),
    F(":status", "425"),
    F(":status", "500"),
    F("accept-language", ""),
    F("access-control-allow-credentials", "FALSE"),
    F("access-control-allow-credentials", "TRUE"),
    F("access-control-allow-headers", "*"),
    F("access-control-allow-methods", "get"),
    F("access-control-allow-methods", "get, post, options"),
    F("access-control-allow-methods", "options"),
    F("access-control-expose-headers", "content-length"),
    F("access-control-request-headers", "content-type"),
    F("access-control-request-method", "get"),
    F("access-control-request-method", "post"),
    F("alt-svc", "clear"),
    F("authorization", ""),
    F("content-security-policy", "script-src 'none'; object-src 'none'; base-uri 'none'"),
    F("early-data", "1"),
    F("expect-ct", ""),
    F("forwarded", ""),
    F("if-range", ""),
    F("origin", ""),
    F("purpose", "prefetch"),
    F("server", ""),
    F("timing-allow-origin", "*"),
    F("upgrade-insecure-requests", "1"),
    F("user-agent", ""),
    F("x-forwarded-for", ""),
    F("x-frame-options", "deny"),
    F("x-frame-options", "sameorigin"),
];

/// Code lengths of symbols 0 to 256; the code is canonical, so they define it.
immutable ubyte[257] codeLength = [
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, 28, 28, 28, 28,
    28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28, 6, 10, 10, 12, 13, 6, 8, 11,
    10, 10, 8, 11, 8, 6, 6, 6, 5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8,
    15, 6, 12, 10, 13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6, 15, 5, 6, 5,
    6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5, 6, 7, 6, 5, 5, 6, 7, 7,
    7, 7, 7, 15, 11, 14, 13, 28, 20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23,
    23, 23, 24, 23, 24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23, 21, 21, 22, 21,
    23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23, 26, 26, 20, 19, 22, 23, 22, 25,
    26, 26, 26, 27, 27, 26, 24, 25, 19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26,
    28, 27, 27, 27, 20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26, 30,
];

struct Canonical
{
    uint[257] code;
    uint[31] first, count, start;
    ushort[257] symbols;
}

Canonical buildCanonical() pure nothrow @safe
{
    Canonical c;
    uint code, at;
    foreach (len; 1 .. 31)
    {
        code <<= 1;
        c.first[len] = code;
        c.start[len] = at;
        foreach (sym; 0 .. 257)
            if (codeLength[sym] == len)
            {
                c.code[sym] = code++;
                c.symbols[at++] = cast(ushort) sym;
                c.count[len]++;
            }
    }
    return c;
}

immutable canonical = buildCanonical();

// ─── The codec under test: static table and literals ─────────────────────────

/// Bounded output; `ok` falls when it is full. No allocation.
struct Out
{
    ubyte[] buf;
    size_t len;
    bool ok = true;

@nogc nothrow @safe:
    void put(ubyte b)
    {
        if (len < buf.length)
            buf[len++] = b;
        else
            ok = false;
    }

    void put(scope const(char)[] s)
    {
        foreach (char c; s)
            put(cast(ubyte) c);
    }

    /// RFC 7541 §5.1: `value` with an `n`-bit prefix below the bits of `head`.
    void integer(ubyte head, uint n, ulong value)
    {
        const max = (1u << n) - 1;
        if (value < max)
            return put(cast(ubyte)(head | value));
        put(cast(ubyte)(head | max));
        for (value -= max; value >= 128; value >>= 7)
            put(cast(ubyte)(value | 128));
        put(cast(ubyte) value);
    }

    /// RFC 9204 §4.1.2: an n-bit prefix string; the H bit is above the prefix.
    void str(ubyte head, uint n, scope const(char)[] s)
    {
        size_t bits;
        foreach (char c; s)
            bits += codeLength[c];
        const coded = (bits + 7) / 8;
        if (coded >= s.length)
        {
            integer(head, n - 1, s.length);
            return put(s);
        }
        integer(cast(ubyte)(head | (1 << (n - 1))), n - 1, coded);
        ulong acc;
        uint have;
        foreach (char c; s)
        {
            acc = (acc << codeLength[c]) | canonical.code[c];
            for (have += codeLength[c]; have >= 8; have -= 8)
                put(cast(ubyte)(acc >> (have - 8)));
        }
        if (have)
            put(cast(ubyte)((acc << (8 - have)) | (0xff >> have)));
    }
}

void encodeStatic(ref Out o, scope const F[] fields) @nogc nothrow @safe
{
    o.put(0); // Required Insert Count 0
    o.put(0); // Base 0
    foreach (ref f; fields)
    {
        ptrdiff_t byName = -1, exact = -1;
        foreach (i, ref e; staticTable)
            if (e.name == f.name)
            {
                if (byName < 0)
                    byName = i;
                if (e.value == f.value)
                {
                    exact = i;
                    break;
                }
            }
        if (exact >= 0)
            o.integer(0b1100_0000, 6, exact);
        else if (byName >= 0)
        {
            o.integer(0b0101_0000, 4, byName);
            o.str(0, 8, f.value);
        }
        else
        {
            o.str(0b0010_0000, 4, f.name);
            o.str(0, 8, f.value);
        }
    }
}

/// Reads one section. `false` is QPACK_DECOMPRESSION_FAILED.
struct In
{
    const(ubyte)[] s;

@nogc nothrow @safe:
    bool integer(uint n, out ulong value)
    {
        if (!s.length)
            return false;
        const max = (1u << n) - 1;
        value = s[0] & max;
        s = s[1 .. $];
        if (value < max)
            return true;
        for (uint shift = 0; s.length && shift <= 56; shift += 7)
        {
            const b = s[0];
            s = s[1 .. $];
            value += cast(ulong)(b & 127) << shift;
            if (value >= 1UL << 62)
                return false;
            if (b < 128)
                return true;
        }
        return false;
    }

    bool str(uint n, ref Out o)
    {
        if (!s.length)
            return false;
        const huffman = (s[0] >> (n - 1)) & 1;
        ulong len;
        if (!integer(n - 1, len) || len > s.length)
            return false;
        auto raw = s[0 .. cast(size_t) len];
        s = s[cast(size_t) len .. $];
        if (!huffman)
        {
            foreach (b; raw)
                o.put(b);
            return o.ok;
        }
        uint code, bits;
        foreach (b; raw)
            foreach_reverse (i; 0 .. 8)
            {
                code = (code << 1) | ((b >> i) & 1);
                if (++bits > 30)
                    return false;
                const at = code - canonical.first[bits];
                if (code >= canonical.first[bits] && at < canonical.count[bits])
                {
                    const sym = canonical.symbols[canonical.start[bits] + at];
                    if (sym == 256)
                        return false;
                    o.put(cast(ubyte) sym);
                    code = bits = 0;
                }
            }
        // The rest is padding: at most 7 bits, all ones.
        return o.ok && bits < 8 && code == (1u << bits) - 1;
    }
}

/// Decoded fields as `name \0 value \0`, comparable and bounded by `o`.
bool decodeStatic(const(ubyte)[] section, ref Out o) @nogc nothrow @safe
{
    auto r = In(section);
    ulong required, base, i;
    if (!r.integer(8, required) || required != 0)
        return false; // capacity 0: MaxEntries is 0, so nothing else is legal
    if (!r.s.length || (r.s[0] & 128)) // sign bit with Required Insert Count 0
        return false;
    if (!r.integer(7, base))
        return false;
    while (r.s.length)
    {
        const b = r.s[0];
        if (b & 0b1000_0000)
        {
            if (!(b & 0b0100_0000) || !r.integer(6, i) || i >= staticTable.length)
                return false;
            o.put(staticTable[cast(size_t) i].name);
            o.put(0);
            o.put(staticTable[cast(size_t) i].value);
        }
        else if (b & 0b0100_0000)
        {
            if (!(b & 0b0001_0000) || !r.integer(4, i) || i >= staticTable.length)
                return false;
            o.put(staticTable[cast(size_t) i].name);
            o.put(0);
            if (!r.str(8, o))
                return false;
        }
        else if (b & 0b0010_0000)
        {
            if (!r.str(4, o))
                return false;
            o.put(0);
            if (!r.str(8, o))
                return false;
        }
        else
            return false; // post-Base forms name the dynamic table
        o.put(0);
    }
    return o.ok;
}

// ─── The oracle ──────────────────────────────────────────────────────────────

const(ubyte)[] filled(ref nghttp3_buf b) => b.pos[0 .. b.last - b.pos];

struct OracleDecoder
{
    nghttp3_qpack_decoder* d;

    this(size_t capacity, size_t blocked)
    {
        assert(nghttp3_qpack_decoder_new(&d, capacity, blocked, nghttp3_mem_default()) == 0);
        assert(nghttp3_qpack_decoder_set_max_dtable_capacity(d, capacity) == 0);
    }

    ~this() => nghttp3_qpack_decoder_del(d);
    @disable this(this);

    bool decode(const(ubyte)[] section, long stream, ref Out o)
    {
        nghttp3_qpack_stream_context* ctx;
        assert(nghttp3_qpack_stream_context_new(&ctx, stream, nghttp3_mem_default()) == 0);
        scope (exit)
            nghttp3_qpack_stream_context_del(ctx);
        for (;;)
        {
            nghttp3_qpack_nv nv;
            ubyte flags;
            const n = nghttp3_qpack_decoder_read_request(d, ctx, &nv, &flags,
                section.ptr, section.length, 1);
            if (n < 0 || (flags & decodeBlocked))
                return false;
            section = section[n .. $];
            if (flags & decodeEmit)
            {
                const name = nghttp3_rcbuf_get_buf(nv.name), value = nghttp3_rcbuf_get_buf(nv.value);
                o.put(cast(const(char)[]) name.base[0 .. name.len]);
                o.put(0);
                o.put(cast(const(char)[]) value.base[0 .. value.len]);
                o.put(0);
                nghttp3_rcbuf_decref(nv.name);
                nghttp3_rcbuf_decref(nv.value);
            }
            if (flags & decodeFinal)
                return o.ok;
            assert(n > 0 || (flags & decodeEmit), "no progress");
        }
    }
}

const(ubyte)[] flat(in F[] fields)
{
    auto a = appender!(ubyte[]);
    foreach (ref f; fields)
    {
        a ~= cast(const(ubyte)[]) f.name;
        a ~= cast(ubyte) 0;
        a ~= cast(const(ubyte)[]) f.value;
        a ~= cast(ubyte) 0;
    }
    return a[];
}

// ─── Octets ──────────────────────────────────────────────────────────────────

struct Octets
{
    size_t sections, encoderStream, decoderStream;
}

/// nghttp3 on both sides. `lag` sections stay unacknowledged at any time.
Octets dynamic(in F[][] corpus, size_t capacity, size_t blocked, size_t lag)
{
    auto mem = nghttp3_mem_default();
    nghttp3_qpack_encoder* e;
    assert(nghttp3_qpack_encoder_new(&e, capacity, mem) == 0);
    scope (exit)
        nghttp3_qpack_encoder_del(e);
    nghttp3_qpack_encoder_set_max_dtable_capacity(e, capacity);
    nghttp3_qpack_encoder_set_max_blocked_streams(e, blocked);
    auto dec = OracleDecoder(capacity, blocked);

    Octets sum;
    ubyte[][] pending; // decoder-stream octets on their way back
    auto scratch = new ubyte[1 << 20];
    foreach (i, fields; corpus)
    {
        nghttp3_nv[] nva;
        foreach (ref f; fields)
            nva ~= nghttp3_nv(cast(const(ubyte)*) f.name.ptr, cast(const(ubyte)*) f.value.ptr,
                f.name.length, f.value.length, 0);
        nghttp3_buf p, r, s;
        scope (exit)
        {
            nghttp3_buf_free(&p, mem);
            nghttp3_buf_free(&r, mem);
            nghttp3_buf_free(&s, mem);
        }
        assert(nghttp3_qpack_encoder_encode(e, &p, &r, &s, i * 4, nva.ptr, nva.length) == 0);
        const section = filled(p) ~ filled(r);
        const updates = filled(s);
        sum.sections += section.length;
        sum.encoderStream += updates.length;

        assert(nghttp3_qpack_decoder_read_encoder(dec.d, updates.ptr, updates.length)
            == updates.length);
        auto o = Out(scratch);
        assert(dec.decode(section, i * 4, o));
        assert(o.buf[0 .. o.len] == flat(fields), "the oracle disagrees with itself");

        auto back = new ubyte[nghttp3_qpack_decoder_get_decoder_streamlen2(dec.d)];
        if (back.length)
        {
            nghttp3_buf b = {back.ptr, back.ptr + back.length, back.ptr, back.ptr};
            nghttp3_qpack_decoder_write_decoder(dec.d, &b);
            sum.decoderStream += back.length;
        }
        pending ~= back;
        if (pending.length > lag)
        {
            if (pending[0].length)
                assert(nghttp3_qpack_encoder_read_decoder(e, pending[0].ptr, pending[0].length)
                    == pending[0].length);
            pending = pending[1 .. $];
        }
    }
    return sum;
}

// ─── Corpus ──────────────────────────────────────────────────────────────────

F[][] readQif(string path)
{
    import std.algorithm : findSplit, startsWith;
    import std.file : readText;
    import std.string : lineSplitter;

    F[][] sections;
    F[] now;
    foreach (line; path.readText.lineSplitter)
    {
        if (line.startsWith("#"))
            continue;
        if (!line.length)
        {
            if (now.length)
                sections ~= now;
            now = null;
            continue;
        }
        const kv = line.findSplit("\t");
        now ~= F(kv[0], kv[2]);
    }
    if (now.length)
        sections ~= now;
    return sections;
}

string random(ref Mt19937 rng, size_t n, string alphabet)
{
    auto s = new char[n];
    foreach (ref c; s)
        c = alphabet[uniform(0, $, rng)];
    return cast(string) s;
}

/// 298 `HEAD` requests to a binary cache: the shape of `ci`'s pipeline plan.
F[][] narinfoRequests(ref Mt19937 rng)
{
    F[][] all;
    foreach (_; 0 .. 298)
        all ~= [
            F(":method", "HEAD"), F(":scheme", "https"), F(":authority", "cache.example.org"),
            F(":path", "/" ~ random(rng, 32, "0123456789abcdfghijklmnpqrsvwxyz") ~ ".narinfo"),
            F("user-agent", "example-pipeline-plan"), F("accept", "*/*"),
        ];
    return all;
}

/// The answers, after a head served by cache.nixos.org on December 30, 2026.
F[][] narinfoResponses(ref Mt19937 rng)
{
    F[][] all;
    foreach (_; 0 .. 298)
        all ~= [
            F(":status", "200"), F("server", "AmazonS3"),
            F("last-modified", format!"Thu, %02d Oct 2026 %02d:%02d:%02d GMT"(uniform(1, 31, rng),
                uniform(0, 24, rng), uniform(0, 60, rng), uniform(0, 60, rng))),
            F("etag", `"` ~ random(rng, 32, "0123456789abcdef") ~ `"`),
            F("x-amz-server-side-encryption", "AES256"), F("content-type", "text/x-nix-narinfo"),
            F("via", "1.1 varnish, 1.1 varnish"), F("accept-ranges", "bytes"),
            F("age", format!"%d"(uniform(0, 2_000_000, rng))),
            F("date", "Wed, 30 Dec 2026 21:54:48 GMT"),
            F("x-served-by", "cache-iad-kiad7000" ~ random(rng, 3, "0123456789")
                ~ "-IAD, cache-sof1510035-SOF"),
            F("x-cache", "HIT, HIT"), F("x-cache-hits", format!"%d, 0"(uniform(1, 400, rng))),
            F("access-control-allow-origin", "*"),
            F("content-length", format!"%d"(uniform(400, 1500, rng))),
        ];
    return all;
}

// ─── Checks ──────────────────────────────────────────────────────────────────

void checkBothWays(string name, in F[][] corpus)
{
    auto oracle = OracleDecoder(0, 0);
    auto wire = new ubyte[1 << 20], text = new ubyte[1 << 20];
    foreach (i, fields; corpus)
    {
        auto o = Out(wire), t = Out(text), u = Out(new ubyte[1 << 18]);
        encodeStatic(o, fields);
        assert(o.ok);
        assert(oracle.decode(o.buf[0 .. o.len], i * 4, t), name ~ ": nghttp3 refuses our section");
        assert(t.buf[0 .. t.len] == flat(fields), name ~ ": nghttp3 reads other fields");
        assert(decodeStatic(o.buf[0 .. o.len], u) && u.buf[0 .. u.len] == flat(fields));
    }
}

/// Malformed for a decoder that advertised capacity 0; each breaks one rule.
void checkRefusals()
{
    static immutable ubyte[][11] bad = [
        [],                          // no prefix
        [0x00],                      // no Base
        [0x01, 0x00, 0xd1],          // Required Insert Count although MaxEntries is 0
        [0x00, 0x80, 0xd1],          // negative Base
        [0x00, 0x00, 0xff, 0x24],    // static index 99, one past the end
        [0x00, 0x00, 0x80],          // indexed, dynamic table
        [0x00, 0x00, 0x10],          // indexed, post-Base
        [0x00, 0x00, 0x40, 0x00],    // name from the dynamic table
        [0x00, 0x00, 0x51, 0x05, 'a'], // value cut short
        [0x00, 0x00, 0x51, 0x82, 0x1f, 0xff], // Huffman: more than 7 bits of padding
        [0x00, 0x00, 0x51, 0x81, 0x18],       // Huffman: padding that is not all ones
    ];
    foreach (i, section; bad)
    {
        auto a = Out(new ubyte[4096]), b = Out(new ubyte[4096]);
        auto oracle = OracleDecoder(0, 0);
        assert(!decodeStatic(section, a), format!"case %d: we accept it"(i));
        // nghttp3 with an empty section and `fin` reads nothing and reports
        // nothing; its connection layer checks for that. Skip the oracle there.
        if (section.length > 1)
            assert(!oracle.decode(section, 0, b), format!"case %d: nghttp3 accepts it"(i));
    }
}

/// Same verdict and same fields on damaged input.
size_t checkMutations(in F[][] corpus, ref Mt19937 rng, size_t rounds, out size_t accepted)
{
    auto wire = new ubyte[1 << 16], x = new ubyte[1 << 20], y = new ubyte[1 << 20];
    size_t differ;
    foreach (_; 0 .. rounds)
    {
        auto o = Out(wire), a = Out(x), b = Out(y);
        const fields = corpus[uniform(0, $, rng)];
        encodeStatic(o, fields[0 .. uniform(1, $ + 1, rng)]);
        if (!o.ok)
            continue;
        auto section = o.buf[0 .. o.len];
        foreach (__; 0 .. uniform(1, 4, rng))
            section[uniform(0, $, rng)] ^= cast(ubyte)(1 << uniform(0, 8, rng));
        if (uniform(0, 4, rng) == 0)
            section = section[0 .. uniform(2, $ + 1, rng)];
        auto oracle = OracleDecoder(0, 0);
        const ours = decodeStatic(section, a), theirs = oracle.decode(section, 0, b);
        accepted += ours;
        if (ours != theirs || (ours && a.buf[0 .. a.len] != b.buf[0 .. b.len]))
        {
            if (!differ++)
                writefln("  first difference: ours %s, nghttp3 %s, section %(%02x%)",
                    ours, theirs, section);
        }
    }
    return differ;
}

void main()
{
    import std.file : exists;
    import std.path : buildPath;
    import std.process : environment;
    import std.string : fromStringz;

    auto rng = Mt19937(20_261_231);
    writefln("oracle: nghttp3 %s", nghttp3_version(0).version_str.fromStringz);

    string[] names = ["narinfo requests", "narinfo responses"];
    F[][][] sets = [narinfoRequests(rng), narinfoResponses(rng)];
    const dir = buildPath(environment.get("REPOS", ""), "http-suites/qifs/qifs");
    if (dir.exists)
        foreach (n; ["fb-req", "fb-resp", "netbsd"])
        {
            names ~= n;
            sets ~= readQif(buildPath(dir, n ~ ".qif"));
        }
    else
        writeln("skipped: the qifs corpus, no clone at $REPOS/http-suites/qifs");

    checkRefusals();
    foreach (i, set; sets)
        checkBothWays(names[i], set);
    writefln("both ways: %s sets agree; 11 malformed sections refused, 9 of them by nghttp3 too", sets.length);

    enum rounds = 300_000;
    size_t accepted, differ;
    foreach (set; sets)
    {
        size_t ok;
        differ += checkMutations(set, rng, rounds / sets.length, ok);
        accepted += ok;
    }
    writefln("mutations: %s inputs, %s still valid, %s verdicts or fields differ\n",
        rounds / sets.length * sets.length, accepted, differ);

    static struct Config
    {
        string label;
        size_t capacity, blocked, lag;
    }

    static immutable Config[] configs = [
        {"nghttp3, capacity 0", 0, 0, 0},
        {"4096, blocked 0, ack at once", 4096, 0, 0},
        {"4096, blocked 0, ack 8 late", 4096, 0, 8},
        {"4096, blocked 100, ack 8 late", 4096, 100, 8},
        {"65536, blocked 100, ack 8 late", 65_536, 100, 8},
    ];
    writefln("%-18s %9s %-32s %8s %8s %8s", "corpus", "sections", "encoder",
        "section", "updates", "back");
    writeln("(octets per section: field section, encoder stream, decoder stream)");
    foreach (i, set; sets)
    {
        size_t plain, ours;
        auto wire = new ubyte[1 << 20];
        foreach (fields; set)
        {
            foreach (ref f; fields)
                plain += f.name.length + f.value.length;
            auto o = Out(wire);
            encodeStatic(o, fields);
            ours += o.len;
        }
        const n = double(set.length);
        writefln("%-18s %9s %-32s %8.1f", names[i], set.length, "names and values as text", plain / n);
        writefln("%-18s %9s %-32s %8.1f", "", "", "ours, static and Huffman", ours / n);
        foreach (ref c; configs)
        {
            const r = dynamic(set, c.capacity, c.blocked, c.lag);
            writefln("%-18s %9s %-32s %8.1f %8.1f %8.1f", "", "", c.label, r.sections / n,
                r.encoderStream / n, r.decoderStream / n);
        }
    }
}
