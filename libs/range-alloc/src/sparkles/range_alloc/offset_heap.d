/**
`OffsetHeap`: O(1) allocation and freeing of variable-sized extents, the books
in a node pool out of band — Sebastian Aaltonen's OffsetAllocator, as the C++
NoGraphicsAPI utility's `HeapAllocator` implements it.

Free ranges sit in 256 bins of a small floating-point size class (3 mantissa
bits), each bin a list; two bitmasks (32 top bins of 8 leaves) find the
smallest non-empty bin that fits with two bit scans. Every range, free or
used, is a node in a doubly linked list by offset, so freeing coalesces with
both neighbours in O(1). The nodes come from a pool sized for
`maxAllocations` (`2 * maxAllocations + 1` nodes), allocated once from the
host allocator.

This port follows `utility/src/heap_allocator.cpp` (`RangeAllocator`) step
for step — given the same requests it places every range at the same offset
(the equivalence benchmark checks this) — and adds what the protocol asks:

$(UL
$(LI $(B Deallocation by extent.) The C++ allocator frees by a token, the
    node index, that it hands out with each range. The protocol's currency is
    the extent alone (the client tracks sizes, never tokens), so a small
    open-addressing table maps a used range's offset to its node.)
$(LI `alignedAllocate`, which splits the alignment padding off the front of
    the chosen free range as a free node of its own.)
$(LI `expand` into a free right neighbour, `owns`, `isLive`, `space`, `empty`,
    `available`, `allocateAll` and `deallocateAll` (the C++ `reset`).)
)

A free looks its extent up by offset and compares the size it finds, so an
extent that is not live is refused, in every build mode.

Placement is complete for `allocate`: it fails only when no free range is
large enough (or `maxAllocations` ranges are live). `alignedAllocate` is
complete too: when the quick search for `n + a - granule` units finds
nothing, it looks at every free range that could hold `n` for an aligned
fit.
*/
module sparkles.range_alloc.offset_heap;

import core.bitop : bsf, bsr;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.mallocator : Mallocator;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.host;

/**
`capacity` units from `base`, in granules of `granule` units (a power of
two: every extent starts on one and occupies whole ones), at most
`maxAllocations` extents live.
*/
struct OffsetHeap(Unit = Bytes, HostAllocator = Mallocator)
{
    alias E = Extent!Unit;

    mixin HostField!HostAllocator;

    private
    {
        ulong base_, granule_;
        uint shift_;          // log2(granule)
        uint capacity_;       // granules
        uint maxAllocations_, allocations_;
        ulong freeGranules_;

        uint usedTopBins_;
        ubyte[topBinCount] usedLeafBins_;
        uint[leafBinCount] binIndices_;
        @system HostArray!Node nodes__;
        @system HostArray!uint freeNodes__;
        uint freeNodeCount_;

        // offset (granules) -> node index of a used range
        @system HostArray!uint keys__, values__;
        uint hashShift_;

        BusyMark busy_;
        RetirementMark mark_;
    }

    // The books, `@system` (`-preview=systemVariables`): they were made from
    // this allocator's host and are returned to it by the destructor, so
    // `@safe` code must not replace one through `.tupleof` (with storage
    // from another host, or by a swap with another allocator's). The
    // allocator's own code reaches each through its private `@trusted`
    // accessor of the old name.
    pragma(inline, true)
    private ref inout(HostArray!Node) nodes_() inout return @trusted pure nothrow @nogc => nodes__;
    pragma(inline, true)
    private ref inout(HostArray!uint) freeNodes_() inout return @trusted pure nothrow @nogc => freeNodes__;
    pragma(inline, true)
    private ref inout(HostArray!uint) keys_() inout return @trusted pure nothrow @nogc => keys__;
    pragma(inline, true)
    private ref inout(HostArray!uint) values_() inout return @trusted pure nothrow @nogc => values__;

    @disable this(this);

    /// The heap; `base` a multiple of `granule`.
    this(ulong base, ulong capacity, uint maxAllocations, ulong granule = 1)
    in (isPow2(granule), "the granule must be a power of two")
    in (base % granule == 0, "the base must lie on a granule")
    in (capacity / granule >= 1 && capacity / granule < uint.max, "1 .. 2^32 - 2 granules")
    in (capacity <= ulong.max - base, "the heap must fit in 64-bit offsets")
    in (maxAllocations >= 1 && maxAllocations <= (uint.max - 1) / 4, "1 .. 2^30 - 1 allocations")
    {
        // A constructor called again (`__ctor`) on an allocator that holds
        // books would pair them with another host, or leak them: halt.
        if (!nodes_.empty || !freeNodes_.empty || !keys_.empty || !values_.empty)
            assert(0, "OffsetHeap: constructed again while it holds books");
        scope (failure)
            dispose(); // a host that throws midway: no destructor runs
        base_ = base;
        granule_ = granule;
        shift_ = bsf(granule);
        capacity_ = cast(uint)(capacity >> shift_);
        maxAllocations_ = maxAllocations;
        const nodeCapacity = maxAllocations * 2 + 1;
        nodes_ = hostMakeArray!Node(books, nodeCapacity);
        freeNodes_ = hostMakeArray!uint(books, nodeCapacity);
        uint bits = 1;
        while ((1UL << bits) < 2UL * maxAllocations)
            ++bits;
        hashShift_ = 64 - bits;
        keys_ = hostMakeArray!uint(books, size_t(1) << bits);
        values_ = hostMakeArray!uint(books, size_t(1) << bits);
        if (nodes_.empty || freeNodes_.empty || keys_.empty || values_.empty)
            assert(0, "out of host memory for the node pool"); // in every build: a constructor returns no failure
        reset();
    }

    static if (stateSize!HostAllocator)
    {
        /// ditto, with a host allocator that has state.
        this(HostAllocator host, ulong base, ulong capacity, uint maxAllocations, ulong granule = 1)
        {
            // A constructor called again (`__ctor`) on an allocator that holds
            // books would pair them with another host, or leak them: halt.
            if (!nodes_.empty || !freeNodes_.empty || !keys_.empty || !values_.empty)
                assert(0, "OffsetHeap: constructed again while it holds books");
            books = host; // the host the books come from (a plain value: no code runs)
            this(base, capacity, maxAllocations, granule);
        }
    }

    ~this()
    {
        dispose();
    }

    private void dispose()
    {
        // The books' own host (`@system`): the allocator they came from.
        disposeBooks(books, nodes_);
        disposeBooks(books, freeNodes_);
        disposeBooks(books, keys_);
        disposeBooks(books, values_);
    }

    /// Every offset is a multiple of the granule.
    ulong alignment() const @safe pure nothrow @nogc
    {
        busy_.check();
        return granule_;
    }

    /// `n` units, or the empty extent.
    E allocate(ulong n) @safe pure nothrow @nogc
    {
        busy_.check();
        if (n == 0 || allocations_ == maxAllocations_ || nodes_.empty)
            return E.init;
        const size = granulesFor(n);
        if (size > capacity_)
            return E.init;
        const index = findFree(cast(uint) size);
        if (index == unused)
            return E.init;
        place(index, cast(uint) size, 0);
        return E(base_ + (ulong(nodeAt(index).offset) << shift_), n);
    }


    /// `n` units at a multiple of `a` (a power of two).
    E alignedAllocate(ulong n, ulong a) @safe pure nothrow @nogc
    in (isPow2(a), "the alignment must be a power of two")
    {
        busy_.check();
        if (a <= granule_)
            return allocate(n);
        if (n == 0 || allocations_ == maxAllocations_ || nodes_.empty)
            return E.init;
        const size = granulesFor(n);
        if (size > capacity_)
            return E.init;
        // Quick: any range of `n + a - granule` units holds an aligned `n`.
        const slack = (a >> shift_) - 1;
        uint index = slack <= capacity_ - size ? findFree(cast(uint)(size + slack)) : unused;
        uint head;
        if (index == unused || !fitsAligned(index, cast(uint) size, a, head))
        {
            // Complete: every free range that could hold `n`, smallest class first.
            index = findAligned(cast(uint) size, a, head);
            if (index == unused)
                return E.init;
        }
        place(index, cast(uint) size, head);
        return E(base_ + (ulong(nodeAt(index).offset) << shift_), n);
    }

    /// `n` rounded up to whole granules.
    ulong goodAllocSize(ulong n) const @safe pure nothrow @nogc
    {
        busy_.check();
        ulong r;
        return tryRoundUp(n, granule_, r) ? r : ulong.max; // past the offsets: no request fits
    }

    /// Returns `e`, coalescing it with free neighbours. `false`, and nothing
    /// changed, when `e` is not live.
    bool deallocate(E e) @safe pure nothrow @nogc
    {
        busy_.check();
        if (!e)
            return true;
        const token = nodeOf(e);
        if (token == unused)
            return false;
        forget(nodeAt(token).offset);
        free(token);
        return true;
    }

    /// Whether `e` is live: handed out, and not returned since.
    bool isLive(E e) const @safe pure nothrow @nogc
    {
        busy_.check();
        return nodeOf(e) != unused;
    }

    /// Any live extent can be freed, in any order.
    bool freesInAnyOrder() const @safe pure nothrow @nogc
    {
        busy_.check();
        return true;
    }

    /// Everything returned: the C++ `reset`. `false`, and nothing changed,
    /// while a retiring allocator has extents of this heap outstanding.
    bool deallocateAll() @safe pure nothrow @nogc
    {
        busy_.check();
        if (mark_.refusesReset)
            return false;
        reset();
        return true;
    }

    /// Who retires into the heap.
    ref RetirementMark retirementMark() return @safe pure nothrow @nogc => mark_;

    /// Whether a call runs over the heap.
    ref BusyMark busyMark() return @safe pure nothrow @nogc => busy_;

    /// The heap's space.
    E space() const @safe pure nothrow @nogc
    {
        busy_.check();
        return E(base_, ulong(capacity_) << shift_);
    }

    /// Whether `e` lies in the heap.
    Ternary owns(E e) const @safe pure nothrow @nogc
    {
        busy_.check();
        return Ternary(inHeap(e));
    }

    // No sum a foreign extent could wrap.
    private bool inHeap(E e) const @safe pure nothrow @nogc
    {
        const at = e.offset - base_, size = ulong(capacity_) << shift_;
        return e.length && e.offset >= base_ && at < size && e.length <= size - at;
    }

    // The node of the live extent `e`, or `unused`.
    private uint nodeOf(E e) const @safe pure nothrow @nogc
    {
        if (!inHeap(e) || (e.offset - base_) & (granule_ - 1))
            return unused;
        const token = lookup(cast(uint)((e.offset - base_) >> shift_));
        return token != unused && nodeAt(token).size == granulesFor(e.length) ? token : unused;
    }

    /// Grows `e` in place, into a free right neighbour. An extent that is
    /// not live does not grow.
    bool expand(ref E e, ulong delta) @safe pure nothrow @nogc
    {
        busy_.check();
        if (!e)
            return delta == 0;
        const token = nodeOf(e);
        if (token == unused || delta > ulong.max - e.length)
            return false;
        const want = granulesFor(e.length + delta);
        auto node = &nodeAt(token);
        if (want > node.size)
        {
            const need = want - node.size;
            const nextIndex = node.neighborNext;
            if (nextIndex == unused || nodeAt(nextIndex).used || nodeAt(nextIndex).size < need)
                return false;
            removeFreeNode(nextIndex);
            auto next = &nodeAt(nextIndex);
            if (next.size == need)
            {
                node.neighborNext = next.neighborNext;
                if (next.neighborNext != unused)
                    nodeAt(next.neighborNext).neighborPrevious = token;
                releaseNode(nextIndex);
            }
            else
            {
                next.offset += cast(uint) need;
                next.size -= cast(uint) need;
                insertFreeNode(nextIndex);
            }
            node.size = cast(uint) want;
            freeGranules_ -= need;
        }
        e.length += delta;
        return true;
    }

    /// `yes` iff nothing is allocated.
    Ternary empty() const @safe pure nothrow @nogc
    {
        busy_.check();
        return Ternary(allocations_ == 0);
    }

    /// The whole heap, if nothing is allocated.
    E allocateAll() @safe pure nothrow @nogc
    {
        busy_.check();
        return allocations_ == 0 ? allocate(ulong(capacity_) << shift_) : E.init;
    }

    /// Free units (in all free ranges together).
    ulong available() const @safe pure nothrow @nogc
    {
        busy_.check();
        return freeGranules_ << shift_;
    }

    /// Live extents, and the most there may be.
    uint allocations() const @safe pure nothrow @nogc
    {
        busy_.check();
        return allocations_;
    }
    /// ditto
    uint maxAllocations() const @safe pure nothrow @nogc
    {
        busy_.check();
        return maxAllocations_;
    }

    /// The largest free range, in units (a scan of the free lists' top bin).
    ulong largestFree() const @safe pure nothrow @nogc
    {
        busy_.check();
        if (usedTopBins_ == 0)
            return 0;
        const top = bsr(usedTopBins_);
        const leaf = bsr(uint(usedLeafBins_[top]));
        uint best;
        for (uint i = binIndices_[top * binsPerLeaf + leaf]; i != unused; i = nodeAt(i).binNext)
            if (nodeAt(i).size > best)
                best = nodeAt(i).size;
        return ulong(best) << shift_;
    }

    /// Host memory the books hold, in bytes: the node pool, its free list and
    /// the offset table (the struct itself aside).
    size_t bookkeepingBytes() const @safe pure nothrow @nogc
    {
        busy_.check();
        return nodes_.length * Node.sizeof + (freeNodes_.length + keys_.length + values_.length) * uint.sizeof;
    }

private:
    enum uint unused = uint.max;

    // Node `i` by reference, for the heap's own code. `@trusted`: the pool
    // lives from the constructor to the destructor, the index is checked,
    // and this is private, so no reference reaches a caller.
    ref inout(Node) nodeAt(size_t i) inout return @trusted pure nothrow @nogc => nodes_.at(i);
    enum uint topBinCount = 32, binsPerLeaf = 8, leafBinCount = topBinCount * binsPerLeaf;
    enum uint mantissaBits = 3, mantissaValue = 1 << mantissaBits, mantissaMask = mantissaValue - 1;

    static struct Node
    {
        uint offset, size;
        uint binPrevious = unused, binNext = unused;
        uint neighborPrevious = unused, neighborNext = unused;
        bool used;
    }

    // `ceil(n / granule)`, with no sum that a huge `n` could wrap to 0.
    ulong granulesFor(ulong n) const @safe pure nothrow @nogc => granulesOf(n, shift_);

    static uint sizeToBinRoundDown(uint size) @safe pure nothrow @nogc
    {
        if (size < mantissaValue)
            return size;
        const mantissaStartBit = bsr(size) - mantissaBits;
        return ((mantissaStartBit + 1) << mantissaBits) | ((size >> mantissaStartBit) & mantissaMask);
    }

    static uint findLowestSetBit(uint bits, uint firstBit) @safe pure nothrow @nogc
    {
        if (firstBit >= 32)
            return unused;
        bits &= ~0u << firstBit;
        return bits == 0 ? unused : bsf(bits);
    }

    void reset() @safe pure nothrow @nogc
    {
        if (nodes_.empty)
            return;
        allocations_ = 0;
        freeNodeCount_ = cast(uint) nodes_.length;
        usedTopBins_ = 0;
        usedLeafBins_[] = 0;
        binIndices_[] = unused;
        foreach (uint i; 0 .. cast(uint) nodes_.length)
        {
            nodeAt(i) = Node.init;
            freeNodes_[i] = i;
        }
        keys_.fill(unused);
        const index = acquireNode();
        nodeAt(index).size = capacity_;
        insertFreeNode(index);
        freeGranules_ = capacity_;
    }

    uint acquireNode() @safe pure nothrow @nogc
    {
        assert(freeNodeCount_ != 0);
        return freeNodes_[--freeNodeCount_];
    }

    void releaseNode(uint index) @safe pure nothrow @nogc
    {
        assert(freeNodeCount_ < nodes_.length);
        nodeAt(index) = Node.init;
        freeNodes_[freeNodeCount_++] = index;
    }

    void insertFreeNode(uint index) @safe pure nothrow @nogc
    {
        auto node = &nodeAt(index);
        const bin = sizeToBinRoundDown(node.size);
        node.used = false;
        node.binPrevious = unused;
        node.binNext = binIndices_[bin];
        if (node.binNext != unused)
            nodeAt(node.binNext).binPrevious = index;
        binIndices_[bin] = index;
        usedLeafBins_[bin / binsPerLeaf] |= cast(ubyte)(1u << (bin % binsPerLeaf));
        usedTopBins_ |= 1u << (bin / binsPerLeaf);
    }

    void removeFreeNode(uint index) @safe pure nothrow @nogc
    {
        auto node = &nodeAt(index);
        assert(!node.used);
        if (node.binPrevious != unused)
        {
            nodeAt(node.binPrevious).binNext = node.binNext;
            if (node.binNext != unused)
                nodeAt(node.binNext).binPrevious = node.binPrevious;
        }
        else
        {
            const bin = sizeToBinRoundDown(node.size);
            const top = bin / binsPerLeaf, leaf = bin % binsPerLeaf;
            assert(binIndices_[bin] == index);
            binIndices_[bin] = node.binNext;
            if (node.binNext != unused)
                nodeAt(node.binNext).binPrevious = unused;
            else
            {
                usedLeafBins_[top] &= cast(ubyte) ~(1u << leaf);
                if (usedLeafBins_[top] == 0)
                    usedTopBins_ &= ~(1u << top);
            }
        }
        node.binPrevious = unused;
        node.binNext = unused;
    }

    // A free node of at least `size` granules (C++ `allocate`'s search).
    uint findFree(uint size) @safe pure nothrow @nogc
    {
        const approximateBin = sizeToBinRoundDown(size);
        uint index = binIndices_[approximateBin];
        while (index != unused && nodeAt(index).size < size)
            index = nodeAt(index).binNext;
        if (index != unused)
            return index;
        const minimumBin = approximateBin + 1;
        uint top = minimumBin / binsPerLeaf;
        uint leaf = unused;
        if (top < topBinCount)
            leaf = findLowestSetBit(usedLeafBins_[top], minimumBin % binsPerLeaf);
        if (leaf == unused)
        {
            top = findLowestSetBit(usedTopBins_, top + 1);
            if (top == unused)
                return unused;
            leaf = bsf(uint(usedLeafBins_[top]));
        }
        return binIndices_[top * binsPerLeaf + leaf];
    }

    // Whether free node `index` holds `size` granules at a multiple of `a`;
    // the granules before that multiple in `head`. The padding is computed
    // and compared in 64 bits and narrowed only once it fits (a padding of
    // 2^32 granules must not truncate to 0); a multiple past the last
    // offset is no fit.
    bool fitsAligned(uint index, uint size, ulong a, out uint head) const @safe pure nothrow @nogc
    {
        const node = nodeAt(index);
        if (node.size < size)
            return false;
        const at = base_ + (ulong(node.offset) << shift_);
        ulong aligned;
        if (!tryRoundUp(at, a, aligned))
            return false;
        const padding = (aligned - at) >> shift_;
        if (padding > node.size - size)
            return false;
        head = cast(uint) padding;
        return true;
    }

    // Every free range of a class that may hold `size`, smallest first: the
    // first with room for `size` granules at a multiple of `a`.
    uint findAligned(uint size, ulong a, out uint head) const @safe pure nothrow @nogc
    {
        foreach (bin; sizeToBinRoundDown(size) .. leafBinCount)
        {
            if (!(usedLeafBins_[bin / binsPerLeaf] >> (bin % binsPerLeaf) & 1))
                continue;
            for (uint i = binIndices_[bin]; i != unused; i = nodeAt(i).binNext)
                if (fitsAligned(i, size, a, head))
                    return i;
        }
        return unused;
    }

    // Takes free node `index`: `head` granules stay free before it, `size`
    // are used, the rest stays free after it.
    void place(uint index, uint size, uint head) @safe pure nothrow @nogc
    {
        removeFreeNode(index);
        if (head)
        {
            const headIndex = acquireNode();
            auto node = &nodeAt(index);
            auto h = &nodeAt(headIndex);
            h.offset = node.offset;
            h.size = head;
            h.neighborPrevious = node.neighborPrevious;
            h.neighborNext = index;
            if (node.neighborPrevious != unused)
                nodeAt(node.neighborPrevious).neighborNext = headIndex;
            node.neighborPrevious = headIndex;
            node.offset += head;
            node.size -= head;
            insertFreeNode(headIndex);
        }
        auto node = &nodeAt(index);
        const originalSize = node.size;
        const originalNext = node.neighborNext;
        assert(originalSize >= size);
        node.size = size;
        node.used = true;
        ++allocations_;
        freeGranules_ -= size;
        if (originalSize != size)
        {
            const remainderIndex = acquireNode();
            node = &nodeAt(index);
            auto remainder = &nodeAt(remainderIndex);
            remainder.offset = node.offset + size;
            remainder.size = originalSize - size;
            remainder.neighborPrevious = index;
            remainder.neighborNext = originalNext;
            if (originalNext != unused)
                nodeAt(originalNext).neighborPrevious = remainderIndex;
            node.neighborNext = remainderIndex;
            insertFreeNode(remainderIndex);
        }
        remember(nodeAt(index).offset, index);
    }

    // C++ `free`: coalesce with free neighbours, then file the result.
    void free(uint token) @safe pure nothrow @nogc
    {
        auto node = &nodeAt(token);
        assert(node.used);
        freeGranules_ += node.size;
        if (node.neighborPrevious != unused && !nodeAt(node.neighborPrevious).used)
        {
            const previousIndex = node.neighborPrevious;
            auto previous = &nodeAt(previousIndex);
            removeFreeNode(previousIndex);
            node.offset = previous.offset;
            node.size += previous.size;
            node.neighborPrevious = previous.neighborPrevious;
            releaseNode(previousIndex);
        }
        if (node.neighborNext != unused && !nodeAt(node.neighborNext).used)
        {
            const nextIndex = node.neighborNext;
            auto next = &nodeAt(nextIndex);
            removeFreeNode(nextIndex);
            node.size += next.size;
            node.neighborNext = next.neighborNext;
            releaseNode(nextIndex);
        }
        if (node.neighborPrevious != unused)
            nodeAt(node.neighborPrevious).neighborNext = token;
        if (node.neighborNext != unused)
            nodeAt(node.neighborNext).neighborPrevious = token;
        insertFreeNode(token);
        --allocations_;
    }

    // ── offset -> node: linear probing, backward-shift deletion ──────────────

    size_t slotOf(uint key) const @safe pure nothrow @nogc
        => cast(size_t)((key * 0x9E3779B97F4A7C15UL) >> hashShift_);

    void remember(uint key, uint node) @safe pure nothrow @nogc
    {
        const mask = keys_.length - 1;
        size_t i = slotOf(key);
        while (keys_[i] != unused)
            i = (i + 1) & mask;
        keys_[i] = key;
        values_[i] = node;
    }

    uint lookup(uint key) const @safe pure nothrow @nogc
    {
        const mask = keys_.length - 1;
        for (size_t i = slotOf(key); keys_[i] != unused; i = (i + 1) & mask)
            if (keys_[i] == key)
                return values_[i];
        return unused;
    }

    void forget(uint key) @safe pure nothrow @nogc
    {
        const mask = keys_.length - 1;
        size_t i = slotOf(key);
        while (keys_[i] != key)
            i = (i + 1) & mask;
        // Backward shift: pull later entries of the cluster into the hole
        // when their home slot does not lie between the hole and them.
        size_t j = i;
        while (true)
        {
            j = (j + 1) & mask;
            if (keys_[j] == unused)
                break;
            const home = slotOf(keys_[j]);
            const between = i <= j ? (home > i && home <= j) : (home > i || home <= j);
            if (!between)
            {
                keys_[i] = keys_[j];
                values_[i] = values_[j];
                i = j;
            }
        }
        keys_[i] = unused;
    }
}

///
@("offsetHeap.basics")
@safe pure nothrow @nogc
unittest
{
    // A 256 MiB GPU heap in 16-byte granules, as the C++ `HeapAllocator`.
    auto heap = OffsetHeap!Bytes(0, 256 << 20, 1024, 16);
    const a = heap.allocate(100);
    const b = heap.allocate(4096);
    assert(a == Extent!Bytes(0, 100) && b.offset == 112);
    assert(heap.goodAllocSize(100) == 112);
    assert(heap.available == (256 << 20) - 112 - 4096);
    assert(heap.deallocate(a));
    assert(!heap.deallocate(a));                        // not live any more
    assert(!heap.deallocate(Extent!Bytes(1 << 30, 1))); // not ours
    assert(heap.deallocate(b));
    assert(heap.empty == Ternary.yes && heap.largestFree == 256 << 20); // coalesced
}

@("offsetHeap.alignedAllocateAndExpand")
@safe pure nothrow @nogc
unittest
{
    auto heap = OffsetHeap!Bytes(0, 1 << 20, 64, 256);
    const a = heap.allocate(300);                  // [0, 512)
    auto b = heap.alignedAllocate(1000, 64 << 10); // the padding stays free
    assert(b.offset == 64 << 10);
    assert(heap.allocate(256).offset == 512);      // into the padding
    assert(heap.expand(b, 10_000) && b.length == 11_000);
    assert(heap.available == (1 << 20) - 512 - 256 - roundUp(11_000, 256));
    assert(heap.deallocate(b) && heap.deallocate(a));
}

@("offsetHeap.alignedAllocateIsComplete")
@safe pure nothrow @nogc
unittest
{
    // 48 granules of 256 B, full, then one free range [4 KiB, 8 KiB): exactly
    // an aligned 4 KiB, which the quick search for n + a - granule cannot find.
    auto heap = OffsetHeap!Bytes(0, 12 << 10, 8, 256);
    const a = heap.allocate(4096);
    const b = heap.allocate(4096);
    const full = heap.allocate(4096);
    assert(!heap.allocate(1));
    assert(heap.deallocate(b));
    const c = heap.alignedAllocate(4096, 4096);
    assert(c.offset == 4096 && c.length == 4096);
    assert(heap.deallocate(c) && heap.deallocate(a) && heap.deallocate(full));
}

@("offsetHeap.maxAllocations")
@safe pure nothrow @nogc
unittest
{
    auto slots = OffsetHeap!Slots(0, 100, 3);
    assert(slots.allocate(1) && slots.allocate(1) && slots.allocate(1));
    assert(!slots.allocate(1)); // the pool's cap, not the space
    assert(slots.available == 97);
}

@("offsetHeap.hugeRequestsAndWideAlignments")
@safe pure nothrow @nogc
unittest
{
    // `(n + 15) >> 4` is 0 for `n` near `ulong.max`: a zero-granule node
    // would be placed at a live offset.
    auto heap = OffsetHeap!Bytes(0, 1024, 16, 16);
    foreach (n; [ulong.max, ulong.max - 14, 1UL << 63])
    {
        assert(!heap.allocate(n));
        assert(!heap.alignedAllocate(n, 64));
    }
    assert(heap.empty == Ternary.yes && heap.available == 1024);
    auto a = heap.allocate(16);
    assert(!heap.expand(a, ulong.max) && a.length == 16);
    assert(heap.allocate(16).offset == 16);

    // A padding of 2^32 granules: no fit, not a misaligned base.
    auto high = OffsetHeap!Bytes(1UL << 32, 1024, 16, 1);
    assert(!high.alignedAllocate(1, 1UL << 33));
    assert(high.alignedAllocate(1, 1UL << 32) == Extent!Bytes(1UL << 32, 1));
}

@("offsetHeap.capFailsAlignedRequests")
@safe pure nothrow @nogc
unittest
{
    // RAL9's second failure condition: at the cap of live extents an
    // aligned request fails though an aligned free range exists.
    auto heap = OffsetHeap!Bytes(0, 64, 1);
    assert(heap.allocate(1) == Extent!Bytes(0, 1));
    assert(heap.largestFree == 63);
    assert(!heap.alignedAllocate(1, 2) && !heap.allocate(1));
    assert(heap.available == 63);
}
