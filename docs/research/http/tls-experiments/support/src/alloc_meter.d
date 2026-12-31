/**
 * Counts every heap request libssl/libcrypto makes, through
 * `CRYPTO_set_mem_functions`. Install it before any other OpenSSL call: OpenSSL
 * refuses the hook once it has allocated.
 *
 * Shared by the programs in `docs/research/http/tls-experiments/`.
 */
module alloc_meter;

import core.stdc.stdlib : free, malloc;
import core.stdc.string : memcpy;

import openssl_shim : CRYPTO_set_mem_functions;

@nogc nothrow:

/// Totals since the hook was installed. One thread only.
struct Meter
{
    size_t allocs; /// `malloc` calls plus `realloc` calls that had to get memory
    size_t frees;  /// blocks returned
    size_t bytes;  /// bytes requested, cumulative
    size_t live;   /// bytes outstanding now
    size_t peak;   /// highest `live` seen since `resetPeak`

    /// The difference between two snapshots.
    Meter since(in Meter earlier) const @safe pure nothrow @nogc
        => Meter(allocs - earlier.allocs, frees - earlier.frees,
            bytes - earlier.bytes, live - earlier.live, peak);

    /// Accumulates a difference.
    void add(in Meter d) @safe pure nothrow @nogc
    {
        allocs += d.allocs;
        frees += d.frees;
        bytes += d.bytes;
        live += d.live;
    }
}

__gshared Meter meter;

void resetPeak() => cast(void) (meter.peak = meter.live);

// The block's size lives in front of it; 16 bytes keep malloc's alignment.
private enum size_t header = 16;

private void account(size_t got, size_t returned)
{
    meter.live += got;
    meter.live -= returned;
    if (meter.live > meter.peak)
        meter.peak = meter.live;
}

private extern (C) void* meteredMalloc(size_t n, const(char)*, int)
{
    if (n == 0)
        return null;
    auto p = cast(ubyte*) malloc(n + header);
    if (p is null)
        return null;
    *cast(size_t*) p = n;
    ++meter.allocs;
    meter.bytes += n;
    account(n, 0);
    return p + header;
}

private extern (C) void meteredFree(void* p, const(char)*, int)
{
    if (p is null)
        return;
    auto block = cast(ubyte*) p - header;
    ++meter.frees;
    account(0, *cast(size_t*) block);
    free(block);
}

private extern (C) void* meteredRealloc(void* p, size_t n, const(char)* file, int line)
{
    if (p is null)
        return meteredMalloc(n, file, line);
    if (n == 0)
    {
        meteredFree(p, file, line);
        return null;
    }
    auto q = meteredMalloc(n, file, line);
    if (q is null)
        return null;
    const old = *cast(size_t*) (cast(ubyte*) p - header);
    memcpy(q, p, old < n ? old : n);
    meteredFree(p, file, line);
    return q;
}

/// Installs the hook; false when OpenSSL has already allocated.
bool installMeter()
    => CRYPTO_set_mem_functions(&meteredMalloc, &meteredRealloc, &meteredFree) == 1;
