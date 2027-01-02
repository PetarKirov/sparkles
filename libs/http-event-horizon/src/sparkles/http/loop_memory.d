/**
The memory of one client: freed blocks stay here for the next request, so that a
workload that runs again asks its source for nothing (HX12, HX15 of
`docs/specs/http/SPEC.md`).
*/
module sparkles.http.loop_memory;

import core.time : Duration, MonoTime, seconds;

import sparkles.base.memory_source : MemorySource;

/**
Blocks in sizes of powers of two, over a source. A block that nobody wanted for
$(LREF keepTime) goes back to the source with the next $(LREF trim). Larger ones than
the last size pass through.

It belongs to one thread, and has to stay where it is while blocks are out.
*/
struct LoopMemory
{
    /// How long a free block waits for its next use.
    enum Duration keepTime = 60.seconds;

    private enum uint smallest = 6, largest = 20; // as powers of two
    private enum ubyte passes = ubyte.max;

    /// In front of every block. Its size keeps what follows aligned.
    private static struct Header
    {
        align(16) size_t size; // that the source gave for the caller
        ubyte class_;
    }

    /// In the place of the caller's bytes while a block is free.
    private static struct Free
    {
        Free* next;
        MonoTime since;
    }

    static assert(Header.sizeof == 16 && Free.sizeof <= 1 << smallest);

    private MemorySource _from;
    private Free*[largest - smallest + 1] _free;
    private size_t _out;

    /// The time at which blocks count as freed. Whoever frees sets it now and then.
    MonoTime now;

    @disable this(this);

@safe pure nothrow @nogc:
    ///
    this(return scope MemorySource from)
    {
        _from = from;
    }

    ~this()
    {
        cast(void) release(MonoTime.max);
    }

    /// This memory as a source.
    MemorySource source() return @trusted => MemorySource(&resize, &this);

    /// What a block for `size` bytes takes from the source.
    static size_t bytesOf(size_t size)
    {
        size_t room = 1 << smallest;
        while (room < size && room < 1 << largest)
            room *= 2;
        return Header.sizeof + (size > room ? size : room);
    }

    /// What an array takes that grew to `size` bytes by doubling, or faster. The blocks
    /// that it has left wait for others.
    static size_t bytesOfGrowing(size_t size)
    {
        size_t all;
        foreach (power; smallest .. largest + 1)
        {
            all += Header.sizeof + (size_t(1) << power);
            if (size <= size_t(1) << power)
                return all;
        }
        // A larger one may be twice as large as needed, and is moved from one that is
        // as large as that.
        return all + 2 * Header.sizeof + 3 * size;
    }

    /// The blocks that are in use.
    size_t inUse() const => _out;

    /// Gives back what was not used for $(LREF keepTime), and returns when the next
    /// block will be due, or `MonoTime.max`.
    MonoTime trim()
    {
        const first = release(now - keepTime);
        return first == MonoTime.max ? first : first + keepTime;
    }

    // Gives back what is free since `until` or longer. Returns the oldest time of the
    // others.
    private MonoTime release(MonoTime until) @trusted
    {
        MonoTime oldest = MonoTime.max;
        foreach (ref list; _free)
            for (auto at = &list; *at !is null;)
            {
                auto block = *at;
                if (block.since <= until)
                {
                    *at = block.next;
                    _from(headerOf(block), 0);
                    continue;
                }
                if (block.since < oldest)
                    oldest = block.since;
                at = &block.next;
            }
        return oldest;
    }

    private static Header* headerOf(void* block) @system => cast(Header*) block - 1;

    private static void* resize(void* context, void* block, size_t size) @system
    {
        auto self = cast(LoopMemory*) context;
        if (size == 0)
        {
            if (block !is null)
                self.free(block);
            return null;
        }
        if (block is null)
            return self.take(size);
        const old = headerOf(block).size;
        if (size <= old && (old == 1 << smallest || size > old / 2))
            return block;
        auto moved = self.take(size);
        if (moved is null)
            return size <= old ? block : null;
        import core.stdc.string : memcpy;

        memcpy(moved, block, size < old ? size : old);
        self.free(block);
        return moved;
    }

    private void* take(size_t size) @system
    {
        uint power = smallest;
        while (power <= largest && size > size_t(1) << power)
            ++power;
        const passes_ = power > largest;
        if (!passes_)
        {
            auto list = &_free[power - smallest];
            if (auto found = *list)
            {
                *list = found.next;
                ++_out;
                return found;
            }
            size = size_t(1) << power;
        }
        if (size > size_t.max - Header.sizeof)
            return null;
        auto made = cast(Header*) _from(null, Header.sizeof + size);
        if (made is null)
            return null;
        *made = Header(size, passes_ ? passes : cast(ubyte)(power - smallest));
        ++_out;
        return made + 1;
    }

    private void free(void* block) @system
    {
        --_out;
        auto header = headerOf(block);
        if (header.class_ == passes)
        {
            _from(header, 0);
            return;
        }
        auto list = &_free[header.class_];
        auto free = cast(Free*) block;
        *free = Free(*list, now);
        *list = free;
    }
}

/// HX12: the same work again takes nothing from the source.
@("loop_memory.warm")
@system unittest
{
    import sparkles.base.memory_source : CountingSource, SourcedArray;

    CountingSource counted;
    {
        auto memory = LoopMemory(counted.source);
        void work()
        {
            auto small = SourcedArray!ubyte(memory.source), large = SourcedArray!uint(memory.source);
            static immutable ubyte[700] bytes = 7;
            foreach (_; 0 .. 50)
                assert(small.put(bytes[]) && large.put(5));
            assert(small[][$ - 1] == 7 && small.length == 35_000);
            // Larger than any size that is kept.
            assert(large.reserve(1 << 20));
        }

        work();
        const asked = counted.requests;
        work();
        assert(counted.requests == asked + 1, "only the one that passes through");
        assert(memory.inUse == 0 && counted.blocks > 0);
    }
    assert(counted.blocks == 0);
}

/// HX15: what nobody wants goes back after its time, and not before.
@("loop_memory.trim")
@system unittest
{
    import sparkles.base.memory_source : CountingSource;

    CountingSource counted;
    auto memory = LoopMemory(counted.source);
    auto source = memory.source;
    memory.now = MonoTime.zero + 1.seconds;
    void*[3] blocks;
    foreach (ref b; blocks)
        b = source(null, 100);
    source(blocks[0], 0);
    memory.now += 10.seconds;
    source(blocks[1], 0);
    assert(memory.trim == MonoTime.zero + 61.seconds && counted.blocks == 3);
    memory.now = MonoTime.zero + 61.seconds;
    assert(memory.trim == MonoTime.zero + 71.seconds && counted.blocks == 2);
    source(source(null, 100), 0); // the other free one was used again
    memory.now += 59.seconds;
    assert(memory.trim == MonoTime.zero + 121.seconds && counted.blocks == 2);
    memory.now += 1.seconds;
    assert(memory.trim == MonoTime.max && counted.blocks == 1 && memory.inUse == 1);
    source(blocks[2], 0);
}

/// A refusal changes nothing, and a block grows and shrinks with its content.
@("loop_memory.resize")
@system unittest
{
    import sparkles.base.memory_source : CountingSource;

    CountingSource counted;
    auto memory = LoopMemory(counted.source);
    auto source = memory.source;
    auto block = cast(ubyte*) source(null, 64);
    block[0 .. 64] = 9;
    counted.refuseFrom = counted.requests;
    assert(source(block, 65) is null && block[63] == 9);
    counted.refuseFrom = size_t.max;
    block = cast(ubyte*) source(block, 3000);
    assert(block[63] == 9 && source(block, 4096) is block && source(block, 2049) is block);
    block = cast(ubyte*) source(block, 64);
    assert(block[63] == 9 && source(null, size_t.max) is null);
    source(block, 0);
    assert(memory.inUse == 0);
}
