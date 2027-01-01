/// The allocator of the tests (oracle O7 of `docs/specs/http/testing.md`).
module sparkles.http.counted_memory;

import core.memory : pureFree, pureRealloc;

import sparkles.http.memory : HttpMemory;

/// Counts what is held, and refuses after a number of requests.
struct CountedMemory
{
    size_t requests, blocks;
    size_t refuseFrom = size_t.max; /// the first request that is refused

    HttpMemory source() return @trusted pure nothrow @nogc => HttpMemory(&resize, &this);

    private static void* resize(void* context, void* block, size_t size) @system pure nothrow @nogc
    {
        auto self = cast(CountedMemory*) context;
        if (size == 0)
        {
            self.blocks -= block !is null;
            pureFree(block);
            return null;
        }
        if (self.requests++ >= self.refuseFrom)
            return null;
        auto made = pureRealloc(block, size);
        self.blocks += block is null && made !is null;
        return made;
    }
}
