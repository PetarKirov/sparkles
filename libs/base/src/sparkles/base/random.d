/// Random bytes that nobody can predict, from the operating system.
module sparkles.base.random;

version (Windows)
{
    pragma(lib, "advapi32");
    private extern (Windows) ubyte SystemFunction036(void* buf, uint len) nothrow @nogc; // RtlGenRandom
}
else version (CRuntime_Bionic)
    private extern (C) void arc4random_buf(void* buf, size_t length) nothrow @nogc;
else version (linux)
    private extern (C) ptrdiff_t getrandom(void* buf, size_t length, uint flags) nothrow @nogc;
else version (Posix)
    private extern (C) void arc4random_buf(void* buf, size_t length) nothrow @nogc;

/**
Fills `bytes` from the secure random source of the operating system, which is fit
for keys. Returns false when the system has none or refuses; `bytes` must not be
used then.
*/
bool fillSecureRandom(scope ubyte[] bytes) @trusted nothrow @nogc
{
    version (Windows)
    {
        for (; bytes.length > 1 << 30; bytes = bytes[1 << 30 .. $])
            if (!SystemFunction036(bytes.ptr, 1 << 30))
                return false;
        return bytes.length == 0 || SystemFunction036(bytes.ptr, cast(uint) bytes.length) != 0;
    }
    else version (CRuntime_Bionic)
    {
        arc4random_buf(bytes.ptr, bytes.length);
        return true;
    }
    else version (linux)
    {
        import core.stdc.errno : EINTR, errno;

        while (bytes.length)
        {
            const n = getrandom(bytes.ptr, bytes.length, 0);
            if (n > 0)
                bytes = bytes[n .. $];
            else if (n == 0 || errno != EINTR)
                return false;
        }
        return true;
    }
    else version (Posix)
    {
        arc4random_buf(bytes.ptr, bytes.length);
        return true;
    }
    else
        return bytes.length == 0;
}

/// Every byte is written, also of a request that the system answers in parts.
@("random.fillSecureRandom")
@system nothrow @nogc unittest
{
    import core.memory : pureFree, pureMalloc;

    assert(fillSecureRandom(null));
    enum size_t size = 1 << 20;
    auto a = (cast(ubyte*) pureMalloc(size))[0 .. size];
    scope (exit)
        pureFree(a.ptr);
    a[] = 0;
    assert(fillSecureRandom(a));
    size_t zeros;
    foreach (b; a)
        zeros += b == 0;
    // 4096 are expected; the distance allowed is over 20 standard deviations.
    assert(zeros > 2700 && zeros < 5500);
    assert(a[0 .. 16] != a[16 .. 32]);
}
