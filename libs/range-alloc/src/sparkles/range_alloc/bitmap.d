/**
`BitmapBlocks`: fixed-size blocks, one bit each, the bitmap out of band.

Phobos's `BitmappedBlock` stores its bitmap at the front of the chunk it
manages; this one keeps it in host memory from a host allocator, so the space
can be a GPU heap or a descriptor heap. Placement is first fit, and so is
complete: `allocate(n)` fails only when no run of free blocks is long enough.
Freed blocks coalesce by construction: a free run is just zero bits.

A summary bitmap (a bit per word of the bitmap, set when the word is full)
lets the search for a free block, and for the start of a run, skip full
words 64 at a time: one-block allocations cost a few bit scans whatever the
fill.

`BitmapBlocks!1` over `Slots` is a descriptor-slot allocator.
*/
module sparkles.range_alloc.bitmap;

import core.bitop : bsf, bsr;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.mallocator : Mallocator;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.host;

/**
`capacity / blockSize` blocks of `blockSize` units (a power of two) from
`base`. Every extent starts on a block; it occupies whole blocks.
*/
struct BitmapBlocks(ulong blockSize, Unit = Bytes, HostAllocator = Mallocator)
if (isPow2(blockSize))
{
    alias E = Extent!Unit;

    /// Every offset is a multiple of the block size.
    enum ulong alignment = blockSize;

    mixin HostField!HostAllocator;

    private ulong base_;
    private ulong blocks_, free_;
    // The books, `@system` (`-preview=systemVariables`): they were made from
    // this allocator's host and are returned to it by the destructor, so
    // `@safe` code must not replace one through `.tupleof` (with storage
    // from another host, or by a swap with another allocator's). The
    // allocator's own code reaches each through its private `@trusted`
    // accessor of the old name.
    private @system HostArray!ulong bits__;  // set = in use; bits past `blocks_` are set
    private @system HostArray!ulong full__;  // bit `w` set = word `w` of `bits_` is full; bits past the words are set
    pragma(inline, true)
    private ref inout(HostArray!ulong) bits_() inout return @trusted pure nothrow @nogc => bits__;
    pragma(inline, true)
    private ref inout(HostArray!ulong) full_() inout return @trusted pure nothrow @nogc => full__;
    private size_t hint_;   // no word before it has a free bit
    private BusyMark busy_;
    private RetirementMark mark_;

    @disable this(this);

    /// Blocks over `[base, base + capacity)`; `base` a multiple of the block size.
    this(ulong base, ulong capacity)
    in (base % blockSize == 0, "the base must lie on a block")
    in (capacity <= ulong.max - base, "the space must fit in 64-bit offsets")
    {
        // A constructor called again (`__ctor`) on an allocator that holds
        // books would pair them with another host, or leak them: halt.
        if (!bits_.empty || !full_.empty)
            assert(0, "BitmapBlocks: constructed again while it holds books");
        scope (failure)
            dispose(); // a host that throws midway: no destructor runs
        base_ = base;
        blocks_ = capacity / blockSize;
        free_ = blocks_;
        bits_ = hostMakeArray!ulong(books, cast(size_t)((blocks_ + 63) / 64));
        full_ = hostMakeArray!ulong(books, (bits_.length + 63) / 64);
        if (blocks_ && (bits_.empty || full_.empty))
            assert(0, "out of host memory for the bitmap"); // in every build: a constructor returns no failure
        sealTail();
    }

    static if (stateSize!HostAllocator)
    {
        /// ditto, with a host allocator that has state.
        this(HostAllocator host, ulong base, ulong capacity)
        {
            // A constructor called again (`__ctor`) on an allocator that holds
            // books would pair them with another host, or leak them: halt.
            if (!bits_.empty || !full_.empty)
                assert(0, "BitmapBlocks: constructed again while it holds books");
            books = host; // the host the books come from (a plain value: no code runs)
            this(base, capacity);
        }
    }

    ~this()
    {
        dispose();
    }

    private void dispose()
    {
        // The books' own host (`@system`): the allocator they came from.
        disposeBooks(books, bits_);
        disposeBooks(books, full_);
    }

    /// `n` units, or the empty extent: the first run of free blocks that fits.
    E allocate(ulong n)
    {
        busy_.check();
        if (n == 0)
            return E.init;
        const count = blocksFor(n);
        if (count > free_)
            return E.init;
        if (count == 1)
        {
            // One block: a bit set, the summary updated when its word fills.
            const i = firstFree();
            if (i == notFound)
                return E.init;
            const w = cast(size_t)(i / 64);
            bits_[w] |= 1UL << (i % 64);
            if (bits_[w] == ulong.max)
                full_[w / 64] |= 1UL << (w % 64);
            --free_;
            return E(base_ + i * blockSize, n);
        }
        const i = findRun(count, 0, 1);
        if (i == notFound)
            return E.init;
        take(i, count);
        return E(base_ + i * blockSize, n);
    }

    /// `n` units at a multiple of `a`: the first aligned run that fits.
    E alignedAllocate(ulong n, ulong a)
    in (isPow2(a), "the alignment must be a power of two")
    {
        busy_.check();
        if (a <= blockSize)
            return allocate(n);
        if (n == 0)
            return E.init;
        const count = blocksFor(n);
        if (count > free_)
            return E.init;
        // Block `i` lies at `base + i * blockSize`: aligned when `i` is
        // `phase` modulo `step`.
        ulong first;
        if (!tryRoundUp(base_, a, first))
            return E.init; // no multiple of `a` at or after the base
        const step = a / blockSize;
        const phase = (first - base_) / blockSize;
        if (phase >= blocks_)
            return E.init;
        const i = findRun(count, phase, step);
        if (i == notFound)
            return E.init;
        take(i, count);
        return E(base_ + i * blockSize, n);
    }

    /// `n` rounded up to whole blocks.
    ulong goodAllocSize(ulong n) const @safe pure nothrow @nogc
    {
        busy_.check();
        ulong r;
        return tryRoundUp(n, blockSize, r) ? r : ulong.max; // past the offsets: no request fits
    }

    /// Returns `e`'s blocks. `false`, and nothing changed, when `e` is not
    /// live: outside the space, off a block, or with a block that is free.
    bool deallocate(E e)
    {
        busy_.check();
        if (!e)
            return true;
        if (!liveHere(e))
            return false;
        const first = (e.offset - base_) / blockSize;
        const count = blocksFor(e.length);
        const word = cast(size_t)(first / 64);
        if (count == 1)
        {
            bits_[word] &= ~(1UL << (first % 64));
            full_[word / 64] &= ~(1UL << (word % 64));
        }
        else
            setRange(first, count, false);
        free_ += count;
        if (word < hint_)
            hint_ = word;
        return true;
    }

    /// Whether `e` is live: on a block, and none of its blocks is free.
    bool isLive(E e) const @safe pure nothrow @nogc
    {
        busy_.check();
        return liveHere(e);
    }

    /// Any live extent can be freed, in any order.
    bool freesInAnyOrder() const @safe pure nothrow @nogc
    {
        busy_.check();
        return true;
    }

    /// Who retires into the blocks.
    ref RetirementMark retirementMark() return @safe pure nothrow @nogc => mark_;

    /// Whether a call runs over the blocks.
    ref BusyMark busyMark() return @safe pure nothrow @nogc => busy_;

    /// The managed blocks.
    E space() const @safe pure nothrow @nogc
    {
        busy_.check();
        return E(base_, blocks_ * blockSize);
    }

    /// Every block returned; `false`, and nothing changed, while a retiring
    /// allocator has extents of these blocks outstanding.
    bool deallocateAll()
    {
        busy_.check();
        if (mark_.refusesReset)
            return false;
        bits_.fill(0);
        full_.fill(0);
        sealTail();
        free_ = blocks_;
        hint_ = 0;
        return true;
    }

    /// Whether `e` lies in the managed blocks.
    Ternary owns(E e) const @safe pure nothrow @nogc
    {
        busy_.check();
        return Ternary(inSpace(e));
    }

    private bool liveHere(E e) const @safe pure nothrow @nogc
        => inSpace(e) && (e.offset - base_) % blockSize == 0
            && allSet((e.offset - base_) / blockSize, blocksFor(e.length));

    // `owns` as a `bool`, for the hot paths: `Ternary`'s constructor is not
    // inlined from a shared Phobos.
    pragma(inline, true)
    private bool inSpace(E e) const @safe pure nothrow @nogc
        => e.length && e.offset >= base_ && e.offset - base_ < blocks_ * blockSize
            && e.length <= blocks_ * blockSize - (e.offset - base_);

    /// Grows `e` in place, into the free blocks after it. An extent that is
    /// not live does not grow.
    bool expand(ref E e, ulong delta)
    {
        busy_.check();
        if (!e)
            return delta == 0;
        if (!liveHere(e) || delta > ulong.max - e.length)
            return false;
        const first = (e.offset - base_) / blockSize;
        const have = blocksFor(e.length);
        const want = blocksFor(e.length + delta);
        if (want > have)
        {
            if (want > blocks_ - first || !allClear(first + have, want - have))
                return false;
            setRange(first + have, want - have, true);
            free_ -= want - have;
        }
        e.length += delta;
        return true;
    }

    /// `yes` iff no block is in use.
    Ternary empty() const @safe pure nothrow @nogc
    {
        busy_.check();
        return Ternary(free_ == blocks_);
    }

    /// Every block, if none is in use.
    E allocateAll()
    {
        busy_.check();
        if (free_ != blocks_ || blocks_ == 0)
            return E.init;
        take(0, blocks_);
        return E(base_, blocks_ * blockSize);
    }

    /// Free units.
    ulong available() const @safe pure nothrow @nogc
    {
        busy_.check();
        return free_ * blockSize;
    }

    /// Blocks managed.
    ulong blocks() const @safe pure nothrow @nogc
    {
        busy_.check();
        return blocks_;
    }

    /// Host memory the books hold, in bytes: the bitmap and its summary.
    size_t bookkeepingBytes() const @safe pure nothrow @nogc
    {
        busy_.check();
        return (bits_.length + full_.length) * ulong.sizeof;
    }

private:
    enum ulong notFound = ulong.max;

    // `ceil(n / blockSize)` with no intermediate overflow: `(n + blockSize -
    // 1) / blockSize` wraps to 0 for `n` near `ulong.max`.
    enum uint blockShift = bsf(blockSize);
    ulong blocksFor(ulong n) const @safe pure nothrow @nogc => granulesOf(n, blockShift);

    void sealTail()
    {
        const tail = blocks_ % 64;
        if (tail)
            bits_[$ - 1] |= ~0UL << tail;
        if (bits_.length)
            noteWord(bits_.length - 1);
        // The summary's bits past the last word: full, never chosen.
        const words = bits_.length % 64;
        if (words)
            full_[$ - 1] |= ~0UL << words;
    }

    void take(ulong first, ulong count)
    {
        setRange(first, count, true);
        free_ -= count;
    }

    // Word `w`'s summary bit, after a change to it.
    pragma(inline, true)
    void noteWord(size_t w) @safe pure nothrow @nogc
    {
        const bit = 1UL << (w % 64);
        if (bits_[w] == ulong.max)
            full_[w / 64] |= bit;
        else
            full_[w / 64] &= ~bit;
    }

    // The first word at or after `w` with a free bit, by the summary; the
    // word count when there is none.
    size_t nextNonFull(size_t w) const @safe pure nothrow @nogc
    {
        if (w >= bits_.length)
            return bits_.length;
        size_t s = w / 64;
        ulong m = ~full_[s] & (~0UL << (w % 64));
        while (m == 0)
        {
            if (++s == full_.length)
                return bits_.length;
            m = ~full_[s];
        }
        return s * 64 + bsf(m);
    }

    // The fast path for one block: the first word with a free bit, found
    // through the summary, a word of it per 4,096 blocks.
    ulong firstFree()
    {
        const w = nextNonFull(hint_);
        hint_ = w;
        if (w == bits_.length)
            return notFound;
        return w * 64 + bsf(~bits_[w]);
    }

    // The first `i` with `i % step == phase % step` (`step` a power of two)
    // and blocks `[i, i + count)` all free. Skips by the last used block in
    // each candidate window, as Boyer–Moore skips by its last mismatch.
    ulong findRun(ulong count, ulong phase, ulong step)
    {
        if (count <= 64 && step <= 64)
            return findShortRun(count, phase, step);
        return findLongRun(count, phase, step);
    }

    // Runs of at most 64 blocks, a word at a time: the free bits of a word and
    // the next, shifted and ANDed in doubling steps, leave a bit at every block
    // that starts `count` free ones. Equivalent to `findLongRun` (tested).
    ulong findShortRun(ulong count, ulong phase, ulong step)
    {
        ulong pattern = ~0UL;
        if (step > 1)
        {
            pattern = 0;
            for (ulong b = phase % step; b < 64; b += step)
                pattern |= 1UL << b;
        }
        // A run starts in a word with a free bit: the summary skips the others.
        for (size_t w = nextNonFull(hint_); w < bits_.length; w = nextNonFull(w + 1))
        {
            ulong lo = ~bits_[w];
            if ((lo & pattern) == 0)
                continue;
            ulong hi = w + 1 < bits_.length ? ~bits_[w + 1] : 0;
            ulong have = 1;
            while (have * 2 <= count)
            {
                lo &= (lo >> have) | (hi << (64 - have));
                hi &= hi >> have;
                have *= 2;
            }
            if (have < count)
            {
                const k = count - have;
                lo &= (lo >> k) | (hi << (64 - k));
            }
            lo &= pattern;
            if (lo)
            {
                const i = w * 64 + bsf(lo);
                return i + count <= blocks_ ? i : notFound;
            }
        }
        return notFound;
    }

    ulong findLongRun(ulong count, ulong phase, ulong step)
    {
        ulong i = alignIndex(nextClear(hint_ * 64), phase, step);
        while (i != notFound && i < blocks_ && count <= blocks_ - i)
        {
            const used = lastSet(i, i + count);
            if (used == notFound)
                return i;
            i = alignIndex(nextClear(used + 1), phase, step);
        }
        return notFound;
    }

    static ulong alignIndex(ulong i, ulong phase, ulong step) @safe pure nothrow @nogc
    {
        if (i == notFound || step == 1)
            return i;
        const p = phase % step;
        const r = i % step;
        const gap = r <= p ? p - r : step - r + p;
        return gap > notFound - 1 - i ? notFound : i + gap; // past every index: none
    }

    // The first free block at or after `i`, or `notFound`.
    ulong nextClear(ulong i) const @safe pure nothrow @nogc
    {
        if (i >= blocks_)
            return notFound;
        size_t w = cast(size_t)(i / 64);
        ulong word = ~bits_[w] & (~0UL << (i % 64));
        while (word == 0)
        {
            if (++w == bits_.length)
                return notFound;
            word = ~bits_[w];
        }
        const r = w * 64 + bsf(word);
        return r < blocks_ ? r : notFound;
    }

    // The last used block in `[from, to)`, or `notFound`.
    ulong lastSet(ulong from, ulong to) const @safe pure nothrow @nogc
    {
        if (from >= to)
            return notFound;
        size_t w = cast(size_t)((to - 1) / 64);
        const firstWord = cast(size_t)(from / 64);
        ulong word = bits_[w] & maskBelow((to - 1) % 64 + 1);
        while (true)
        {
            if (w == firstWord)
                word &= ~0UL << (from % 64);
            if (word)
                return w * 64 + bsr(word);
            if (w == firstWord)
                return notFound;
            word = bits_[--w];
        }
    }

    bool allClear(ulong first, ulong count) const @safe pure nothrow @nogc
        => lastSet(first, first + count) == notFound;

    bool allSet(ulong first, ulong count) const @safe pure nothrow @nogc
    {
        for (ulong i = first, end = first + count; i < end;)
        {
            const lo = i % 64;
            const n = end - i < 64 - lo ? end - i : 64 - lo;
            if (~bits_[cast(size_t)(i / 64)] & (maskBelow(n) << lo))
                return false;
            i += n;
        }
        return true;
    }

    static ulong maskBelow(ulong n) @safe pure nothrow @nogc => n >= 64 ? ~0UL : (1UL << n) - 1;

    void setRange(ulong first, ulong count, bool value) @safe pure nothrow @nogc
    {
        ulong i = first;
        const end = first + count;
        while (i < end)
        {
            const w = cast(size_t)(i / 64);
            const lo = i % 64;
            const n = end - i < 64 - lo ? end - i : 64 - lo;
            const mask = maskBelow(n) << lo;
            if (value)
                bits_[w] |= mask;
            else
                bits_[w] &= ~mask;
            noteWord(w);
            i += n;
        }
    }
}


///
@("bitmap.descriptorSlots")
@safe pure nothrow @nogc
unittest
{
    // 4096 texture descriptor slots; slot 0 is the placeholder, taken first.
    auto slots = BitmapBlocks!(1, Slots)(0, 4096);
    assert(slots.allocate(1) == Extent!Slots(0, 1));
    const a = slots.allocate(1), b = slots.allocate(1);
    assert(a.offset == 1 && b.offset == 2);
    assert(slots.deallocate(a));
    assert(slots.allocate(1) == a); // first fit: the hole is reused
    assert(slots.available == 4093);
}

@("bitmap.runsAndAlignment")
@safe pure nothrow @nogc
unittest
{
    // A 32 MiB heap in 64 KiB blocks, at offset 0.
    auto heap = BitmapBlocks!(64 << 10)(0, 32 << 20);
    assert(heap.blocks == 512);
    const a = heap.allocate(1000 << 10);         // 16 blocks
    const b = heap.allocate(130 << 10);          // 3 blocks
    const c = heap.alignedAllocate(64 << 10, 1 << 20);
    assert(a.offset == 0 && b.offset == 1024 << 10);
    assert(c.offset == 2 << 20);                 // the next MiB boundary
    assert(heap.deallocate(b));
    assert(heap.allocate(150 << 10).offset == 1024 << 10); // B's hole
    assert(heap.owns(Extent!Bytes(32 << 20, 1)) == Ternary.no);
}

@("bitmap.doubleFreesAreRefused")
@safe pure nothrow @nogc
unittest
{
    auto s = BitmapBlocks!(4, Slots)(0, 1024);
    const a = s.allocate(300), b = s.allocate(4), c = s.allocate(8);
    assert(s.isLive(a) && s.isLive(b) && s.isLive(c));
    assert(s.deallocate(b) && !s.isLive(b) && !s.deallocate(b));
    assert(s.deallocate(a) && s.deallocate(c));           // one free run now
    assert(!s.deallocate(a) && !s.deallocate(b) && !s.deallocate(c));
    assert(s.available == 1024 && s.empty == Ternary.yes);
    // A part of it is handed out again: the rest of `a` is still free.
    const d = s.allocate(4);
    assert(d.offset == a.offset && !s.isLive(a) && !s.deallocate(a) && s.deallocate(d));
    // Off a block, or outside.
    const e = s.allocate(8);
    assert(!s.deallocate(Extent!Slots(e.offset + 1, 3)) && !s.deallocate(Extent!Slots(1024, 4)));
    Extent!Slots gone = a;
    assert(!s.expand(gone, 4) && gone == a);
    assert(s.deallocate(e));
}

@("bitmap.expandAllocateAllDeallocateAll")
@safe pure nothrow @nogc
unittest
{
    auto s = BitmapBlocks!(4, Slots)(8, 64);
    auto e = s.allocate(3);
    assert(s.expand(e, 1) && s.available == 60); // within its block
    assert(s.expand(e, 4) && s.available == 56);  // one more block
    const f = s.allocate(1);
    assert(!s.expand(e, 1));                      // f is in the way
    assert(s.allocateAll.length == 0);
    assert(s.deallocateAll() && s.empty == Ternary.yes);
    assert(s.allocateAll == Extent!Slots(8, 64));
    assert(f.offset == 16);
}

@("bitmap.shortRunsEqualLongRunSearch")
@safe pure nothrow @nogc
unittest
{
    // The word-parallel search for short runs and the general one agree.
    auto a = BitmapBlocks!(1, Slots)(0, 1000);
    ulong state = 777;
    foreach (step; 0 .. 5000)
    {
        state = state * 6364136223846793005UL + 1442695040888963407UL;
        const count = 1 + (state >> 40) % 70;
        const alignStep = 1UL << ((state >> 20) % 8);
        const phase = (state >> 50) % alignStep;
        if ((state >> 33) % 3)
        {
            const fast = count <= 64 && alignStep <= 64 ? a.findShortRun(count, phase, alignStep)
                : a.findLongRun(count, phase, alignStep);
            const slow = a.findLongRun(count, phase, alignStep);
            assert(fast == slow);
            if (slow != a.notFound)
                a.take(slow, count);
        }
        else
        {
            const pick = (state >> 13) % 1000;
            if (a.bits_[cast(size_t)(pick / 64)] >> (pick % 64) & 1)
            {
                a.setRange(pick, 1, false);
                ++a.free_;
                if (pick / 64 < a.hint_)
                    a.hint_ = cast(size_t)(pick / 64);
            }
        }
    }
}

@("bitmap.fastPathEqualsRunSearch")
@safe pure nothrow @nogc
unittest
{
    // The one-block fast path and the general run search agree.
    auto a = BitmapBlocks!(1, Slots)(0, 300);
    ulong state = 12345;
    foreach (step; 0 .. 2000)
    {
        state = state * 6364136223846793005UL + 1442695040888963407UL;
        const pick = (state >> 33) % 300;
        if ((state >> 20) & 1)
        {
            const viaRun = a.findLongRun(1, 0, 1);
            const viaFast = a.firstFree();
            assert(viaRun == viaFast);
            if (viaFast != a.notFound)
                a.take(viaFast, 1);
        }
        else if (a.bits_[cast(size_t)(pick / 64)] >> (pick % 64) & 1)
            assert(a.deallocate(Extent!Slots(pick, 1)));
    }
}

@("bitmap.hugeRequestsNeverWrap")
@safe pure nothrow @nogc
unittest
{
    // `(n + 15) / 16` is 0 for `n == ulong.max`: a zero-block run would be
    // "found", nothing marked, and the offset handed out again.
    auto heap = BitmapBlocks!16(0, 1024);
    foreach (n; [ulong.max, ulong.max - 14, 1UL << 63])
    {
        assert(!heap.allocate(n));
        assert(!heap.alignedAllocate(n, 64));
        assert(!heap.alignedAllocate(n, 1UL << 63));
    }
    assert(heap.available == 1024 && heap.empty == Ternary.yes);
    auto a = heap.allocate(16);
    assert(a == Extent!Bytes(0, 16));
    assert(!heap.expand(a, ulong.max));        // `length + delta` would wrap
    assert(!heap.expand(a, ulong.max - 15));
    assert(a.length == 16 && heap.available == 1008);
    assert(heap.allocate(16).offset == 16);   // not `a`'s block again

    // An alignment past the space's end, at a base near the top of the offsets.
    auto top = BitmapBlocks!16(ulong.max - 1039, 1024); // ends at 2^64 - 16
    assert(!top.alignedAllocate(16, 1UL << 63));
    assert(top.alignedAllocate(16, 32).length == 16);
}
