/**
What the TLS library takes from the C heap (TLE10 of `docs/specs/tls/SPEC.md`).
*/
module sparkles.tls.memory;

import core.atomic : atomicFetchAdd, atomicFetchSub, atomicLoad, atomicStore, cas, MemoryOrder;
import core.stdc.stdlib : free, malloc;
import core.stdc.string : memcpy;

import sparkles.tls.c : CRYPTO_set_mem_functions;

/// How much memory the TLS library holds.
struct TlsMemory
{
    bool isKnown;   /// whether the counter was installed
    size_t current; /// bytes held now, by every user of the library in the process
    size_t highest; /// the most that were held at one time
}

private shared bool counting;
private shared size_t held, most;

/**
Counts the TLS library's memory from now on, for the whole process. Call it at
the start of the program: it returns false when the library has already
allocated. AWS-LC cannot tell, and freeing memory from before the call would
then break the heap.
*/
bool installTlsMemoryCounter() @trusted nothrow @nogc
{
    if (atomicLoad(counting))
        return true;
    if (!CRYPTO_set_mem_functions(&countedMalloc, &countedRealloc, &countedFree))
        return false;
    atomicStore(counting, true);
    return true;
}

/// ditto
TlsMemory tlsMemory() @safe nothrow @nogc
    => atomicLoad(counting) ? TlsMemory(true, atomicLoad(held), atomicLoad(most)) : TlsMemory.init;

// The size of a block is kept in front of it; 16 bytes preserve the alignment.
private enum size_t header = 16;

private void* allocate(size_t n) nothrow @nogc
{
    if (n == 0 || n > size_t.max - header)
        return null;
    auto block = cast(ubyte*) malloc(n + header);
    if (block is null)
        return null;
    *cast(size_t*) block = n;
    const now = atomicFetchAdd!(MemoryOrder.raw)(held, n) + n;
    for (size_t seen = atomicLoad!(MemoryOrder.raw)(most); now > seen;
        seen = atomicLoad!(MemoryOrder.raw)(most))
        if (cas(&most, seen, now))
            break;
    return block + header;
}

private void release(void* p) nothrow @nogc
{
    if (p is null)
        return;
    auto block = cast(ubyte*) p - header;
    atomicFetchSub!(MemoryOrder.raw)(held, *cast(size_t*) block);
    free(block);
}

private void* resize(void* p, size_t n) nothrow @nogc
{
    if (p is null)
        return allocate(n);
    if (n == 0)
    {
        release(p);
        return null;
    }
    auto grown = allocate(n);
    if (grown is null)
        return null;
    const old = *cast(size_t*)(cast(ubyte*) p - header);
    memcpy(grown, p, old < n ? old : n);
    release(p);
    return grown;
}

private extern (C) nothrow @nogc
{
    // Who asked is not used; AWS-LC does not say.
    void* countedMalloc(size_t n, const(char)*, int) => allocate(n);
    void* countedRealloc(void* p, size_t n, const(char)*, int) => resize(p, n);
    void countedFree(void* p, const(char)*, int) => release(p);
}
