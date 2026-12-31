#!/usr/bin/env dub
/+ dub.sdl:
    name "http_platform_decompress"
    targetType "executable"
    targetPath "build"
    dflags "-preview=in"
    // Encoders make the inputs; a client links the decoders only.
    libs "brotlidec" "brotlienc" "brotlicommon" "zstd" platform="posix"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What one response decoder costs in memory, for the three codings an HTTP
 * client offers: gzip from the zlib inside Phobos, brotli and zstd from their
 * own libraries.
 *
 * Every byte goes through allocation hooks the library offers, so the numbers
 * are requests and not guesses. The peer chooses the window, and with it the
 * memory, up to a limit the decoder sets: the last lines show that limit work.
 * The C functions are declared here by hand. Each library needs about five.
 *
 * On Windows, link the three static libraries: docs/research/http/platforms.md
 * has the command.
 *
 * ---
 * ci run docs/research/http/platform-experiments/decompress.d
 * ---
 */
module http_platform_decompress;

import core.stdc.stdio : printf;
import core.stdc.stdlib : free, malloc;
import core.time : MonoTime;
import etc.c.zlib;

// ── the C interfaces ────────────────────────────────────────────────────────

extern (C) nothrow @nogc
{
    alias Alloc = void* function(void* opaque, size_t size);
    alias Free = void function(void* opaque, void* address);

    // <brotli/decode.h>, <brotli/encode.h>
    struct BrotliDecoderState;
    BrotliDecoderState* BrotliDecoderCreateInstance(Alloc, Free, void* opaque);
    void BrotliDecoderDestroyInstance(BrotliDecoderState*);
    int BrotliDecoderDecompressStream(BrotliDecoderState*, size_t* availableIn, const(ubyte)** nextIn,
        size_t* availableOut, ubyte** nextOut, size_t* totalOut);
    int BrotliEncoderCompress(int quality, int lgwin, int mode, size_t inputSize, const(ubyte)* input,
        size_t* encodedSize, ubyte* encoded);
    uint BrotliDecoderVersion();

    // <zstd.h>
    struct ZstdDctx;
    struct ZstdCctx;
    struct ZstdMemory
    {
        Alloc allocate;
        Free release;
        void* opaque;
    }

    struct ZstdOut
    {
        void* dst;
        size_t size, pos;
    }

    struct ZstdIn
    {
        const(void)* src;
        size_t size, pos;
    }

    /// Declared under ZSTD_STATIC_LINKING_ONLY: the shared library may drop it.
    ZstdDctx* ZSTD_createDCtx_advanced(ZstdMemory);
    size_t ZSTD_freeDCtx(ZstdDctx*);
    size_t ZSTD_DCtx_setParameter(ZstdDctx*, int parameter, int value);
    size_t ZSTD_decompressStream(ZstdDctx*, ZstdOut*, ZstdIn*);
    uint ZSTD_isError(size_t);
    const(char)* ZSTD_getErrorName(size_t);
    const(char)* ZSTD_versionString();
    ZstdCctx* ZSTD_createCCtx();
    size_t ZSTD_freeCCtx(ZstdCctx*);
    size_t ZSTD_CCtx_setParameter(ZstdCctx*, int parameter, int value);
    size_t ZSTD_compress2(ZstdCctx*, void* dst, size_t capacity, const(void)* src, size_t size);
}

enum zstdDecoderWindowLogMax = 100, zstdLevel = 100, zstdWindowLog = 101;
enum brotliNeedsOutput = 3, brotliSuccess = 1;

// ── counting ────────────────────────────────────────────────────────────────

struct Meter
{
    size_t live, peak, calls;
}

enum header = 16;

extern (C) void* counted(void* opaque, size_t size) nothrow @nogc
{
    auto m = cast(Meter*) opaque;
    auto p = cast(ubyte*) malloc(size + header);
    if (p is null)
        return null;
    *cast(size_t*) p = size;
    m.live += size;
    ++m.calls;
    if (m.live > m.peak)
        m.peak = m.live;
    return p + header;
}

extern (C) void released(void* opaque, void* address) nothrow @nogc
{
    if (address is null)
        return;
    auto p = cast(ubyte*) address - header;
    (cast(Meter*) opaque).live -= *cast(size_t*) p;
    free(p);
}

extern (C) void* countedItems(void* opaque, uint items, uint size) nothrow @nogc
    => counted(opaque, size_t(items) * size);

// ── one decode each, 16 KiB of output at a time ─────────────────────────────

__gshared ubyte[16 << 10] piece;

struct Decoded
{
    size_t bytes;
    ulong sum;
    Meter memory;
    bool ok;
    const(char)* why = "";
}

ulong add(ulong sum, scope const(ubyte)[] bytes)
{
    foreach (b; bytes)
        sum = sum * 31 + b;
    return sum;
}

Decoded gunzip(const(ubyte)[] input)
{
    Decoded d;
    z_stream s;
    s.zalloc = cast(typeof(s.zalloc)) &countedItems;
    s.zfree = cast(typeof(s.zfree)) &released;
    s.opaque = &d.memory;
    if (inflateInit2(&s, 15 + 16 /* gzip wrapper */) != Z_OK)
        return d;
    s.next_in = cast(ubyte*) input.ptr;
    s.avail_in = cast(uint) input.length;
    int rc = Z_OK;
    while (rc == Z_OK)
    {
        s.next_out = piece.ptr;
        s.avail_out = piece.length;
        rc = inflate(&s, Z_NO_FLUSH);
        const n = piece.length - s.avail_out;
        d.sum = add(d.sum, piece[0 .. n]);
        d.bytes += n;
    }
    d.ok = rc == Z_STREAM_END;
    inflateEnd(&s);
    return d;
}

Decoded unbrotli(const(ubyte)[] input)
{
    Decoded d;
    auto s = BrotliDecoderCreateInstance(&counted, &released, &d.memory);
    size_t left = input.length;
    auto at = input.ptr;
    int rc = brotliNeedsOutput;
    while (rc == brotliNeedsOutput)
    {
        size_t room = piece.length;
        ubyte* to = piece.ptr;
        rc = BrotliDecoderDecompressStream(s, &left, &at, &room, &to, null);
        const n = piece.length - room;
        d.sum = add(d.sum, piece[0 .. n]);
        d.bytes += n;
    }
    d.ok = rc == brotliSuccess;
    BrotliDecoderDestroyInstance(s);
    return d;
}

Decoded unzstd(const(ubyte)[] input, int windowLogMax)
{
    Decoded d;
    auto s = ZSTD_createDCtx_advanced(ZstdMemory(&counted, &released, &d.memory));
    ZSTD_DCtx_setParameter(s, zstdDecoderWindowLogMax, windowLogMax);
    auto from = ZstdIn(input.ptr, input.length, 0);
    for (;;)
    {
        auto to = ZstdOut(piece.ptr, piece.length, 0);
        const rc = ZSTD_decompressStream(s, &to, &from);
        if (ZSTD_isError(rc))
        {
            d.why = ZSTD_getErrorName(rc);
            break;
        }
        d.sum = add(d.sum, piece[0 .. to.pos]);
        d.bytes += to.pos;
        if (rc == 0)
        {
            d.ok = true;
            break;
        }
        if (from.pos == from.size && to.pos == 0)
            break; // truncated
    }
    ZSTD_freeDCtx(s);
    return d;
}

// ── inputs ──────────────────────────────────────────────────────────────────

/// Text-like bytes that no window can remove entirely.
void fill(ubyte[] into)
{
    uint state = 1;
    foreach (i, ref b; into)
    {
        state = state * 1_664_525 + 1_013_904_223;
        b = cast(ubyte)("etaoin shrdlu<>/=\"\n"[(state >> 24) % 19]);
    }
}

void report(const(char)* coding, const(char)* window, size_t encoded, in Decoded d, ulong wanted, double ms)
{
    if (!d.ok)
    {
        printf("%-6s %-22s %9zu   refused: %s, after %.1f KiB\n", coding, window, encoded, d.why,
            d.memory.peak / 1024.0);
        return;
    }
    assert(d.sum == wanted, "the decoder returned other bytes");
    assert(d.memory.live == 0, "the decoder kept memory");
    printf("%-6s %-22s %9zu %10.1f %6zu %9.0f\n", coding, window, encoded, d.memory.peak / 1024.0, d.memory.calls,
        d.bytes / 1e6 / (ms / 1e3));
}

int main()
{
    enum size = 32 << 20;
    auto plain = (cast(ubyte*) malloc(size))[0 .. size];
    auto packed = (cast(ubyte*) malloc(size * 2))[0 .. size * 2];
    scope (exit)
    {
        free(plain.ptr);
        free(packed.ptr);
    }
    fill(plain);

    const bv = BrotliDecoderVersion();
    printf("zlib %s (in Phobos), brotli %u.%u.%u, zstd %s\n\n", zlibVersion(), bv >> 24, bv >> 12 & 0xfff,
        bv & 0xfff, ZSTD_versionString());
    printf("coding window                    input   peak KiB  calls      MB/s\n");

    foreach (length; [4 << 10, size])
    {
        const input = plain[0 .. length];
        const wanted = add(0, input);

        // gzip: the window is at most 32 KiB.
        z_stream z;
        deflateInit2(&z, 1, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY);
        z.next_in = cast(ubyte*) input.ptr;
        z.avail_in = cast(uint) input.length;
        z.next_out = packed.ptr;
        z.avail_out = cast(uint) packed.length;
        const done = deflate(&z, Z_FINISH);
        assert(done == Z_STREAM_END);
        const gz = packed[0 .. packed.length - z.avail_out];
        deflateEnd(&z);
        auto start = MonoTime.currTime;
        auto d = gunzip(gz);
        report("gzip", length == size ? "32 KiB, 32 MiB body" : "32 KiB, 4 KiB body", gz.length, d, wanted,
            (MonoTime.currTime - start).total!"usecs" / 1e3);

        foreach (log; [16, 22, 24])
        {
            size_t n = packed.length;
            const rc = BrotliEncoderCompress(1, log, 0, input.length, input.ptr, &n, packed.ptr);
            assert(rc == 1);
            start = MonoTime.currTime;
            auto b = unbrotli(packed[0 .. n]);
            char[40] name = 0;
            import core.stdc.stdio : snprintf;

            snprintf(name.ptr, name.length, "2^%d, %d KiB body", log, length >> 10);
            report("br", name.ptr, n, b, wanted, (MonoTime.currTime - start).total!"usecs" / 1e3);
        }

        foreach (log; [17, 23, 25])
        {
            auto c = ZSTD_createCCtx();
            ZSTD_CCtx_setParameter(c, zstdLevel, 1);
            ZSTD_CCtx_setParameter(c, zstdWindowLog, log);
            const n = ZSTD_compress2(c, packed.ptr, packed.length, input.ptr, input.length);
            ZSTD_freeCCtx(c);
            assert(!ZSTD_isError(n));
            start = MonoTime.currTime;
            auto x = unzstd(packed[0 .. n], 23); // RFC 9659: at most 8 MiB for HTTP
            char[40] name = 0;
            import core.stdc.stdio : snprintf;

            snprintf(name.ptr, name.length, "2^%d, %d KiB body", log, length >> 10);
            report("zstd", name.ptr, n, x, wanted, (MonoTime.currTime - start).total!"usecs" / 1e3);
        }
    }
    return 0;
}
