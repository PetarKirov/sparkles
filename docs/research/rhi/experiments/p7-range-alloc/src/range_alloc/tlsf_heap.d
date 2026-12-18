/**
`TlsfHeap`: two-level segregated fit whose boundary tags live out of band, so
that freeing needs nothing but the extent.

The bins are `OffsetHeap`'s: free ranges in size classes of `2^subBinBits`
sub-bins per power of two, a list per class, two bitmasks to find the
smallest non-empty class that fits. What differs is how a free finds its
neighbours:

$(UL
$(LI $(B Only free ranges have nodes.) A used range is described by its
    extent alone (the offset and the length the client gives back), so it
    needs no node and no lookup. A free range is a node in a pool of
    `maxAllocations + 1`: there are never more free ranges than live ones
    plus one, because free ranges always coalesce.)
$(LI $(B A boundary table maps a granule to the free range it bounds.) The
    first and the last granule of every free range hold its node; every other
    entry is empty, and the table is kept exact. Freeing `[g, g + s)` reads
    entry `g - 1` (a free left neighbour ends there) and entry `g + s` (a free
    right neighbour starts there): two loads from one or two cache lines, and
    no hash.)
$(LI $(B The table is dense, or paged.) By default it is one array, an
    entry (4 bytes) per granule. With `leafBits` set it is a two-level table
    of leaves of `2^leafBits` entries, each made from the host allocator the
    first time a range boundary falls in it, so its memory follows the part
    of the space in use, not the space's size, for a few instructions more
    per operation. An allocation makes the leaves its own boundaries need, so
    `deallocate` never allocates.)
$(LI $(B Indices are masked, not checked.) The pool and the table are
    `MaskedArray`s, which the hot paths index through borrowed
    `MaskedView`s: each access costs an `and`, not a bounds check, and an
    index the invariants did not keep in range still stays in the array.)
$(LI $(B Allocation keeps the free node.) Taking the front of a free range
    moves the node's offset; only an exact fit releases it.)
)

With the default `subBinBits = 3` the bins, the search and the order of
every list are the C++ `RangeAllocator`'s, so `allocate` places every range
where it does (the benchmark checks this on 1.27 M allocations).

`allocate` is complete: it fails only when no free range is large enough (or
`maxAllocations` ranges are live, or the host is out of memory for a leaf).
`alignedAllocate` is complete too: when the quick search for `n + a -
granule` units finds nothing, it looks at every free range that could hold
`n` for an aligned fit.

`deallocate` trusts the extent: it must be one this heap handed out (an
`expand`ed one with its new length). It refuses an extent outside the heap
or off the granule; in debug builds also one whose first or last granule
bounds a free range (most double frees). It cannot see every misuse, as no
allocator without a record of its used ranges can.
*/
module range_alloc.tlsf_heap;

import core.bitop : bsf, bsr;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.mallocator : Mallocator;

import range_alloc.extent;
import range_alloc.host;

/**
`capacity` units from `base`, in granules of `granule` units (a power of
two: every extent starts on one and occupies whole ones), at most
`maxAllocations` extents live. `subBinBits` sets the bins' precision: `2^n`
classes per power of two (3 is the C++ original's). The boundary table's
leaves hold `2^leafBits` granules each; `leafBits = 0` makes it one dense
array of an entry per granule, made with the heap.
*/
struct TlsfHeap(Unit = Bytes, HostAllocator = Mallocator, uint subBinBits = 3, uint leafBits = 0)
if (subBinBits >= 1 && subBinBits <= 5 && (leafBits == 0 || (leafBits >= 4 && leafBits <= 24)))
{
    alias E = Extent!Unit;

    mixin HostField!HostAllocator;

    private enum bool dense = leafBits == 0;
    private enum size_t leafSize = size_t(1) << leafBits;
    private enum uint leafMask = cast(uint) leafSize - 1;
    private alias Leaf = uint[leafSize];
    static if (dense)
        private alias LeafEntry = uint;
    else
        private alias LeafEntry = void*; // a `Leaf*`, as `void*`: no value read leaks a leaf (`HostArray`)
    private alias Leaves = MaskedView!LeafEntry;

    private
    {
        ulong base_, granule_;
        uint shift_;          // log2(granule)
        uint capacity_;       // granules
        uint maxAllocations_, allocations_;
        ulong freeGranules_;

        Bins bins_;
        // `@system`, as `leaves_`: made from `host`, returned to it; reached
        // through `nodes_()` (and `nodesView`).
        @system MaskedArray!Node nodes__;
        uint spare_ = none;   // the pool's unused nodes, linked through `next`

        // granule -> 1 + the free node it bounds, or 0; paged or dense
        // `@system` (`-preview=systemVariables`): in a paged heap every
        // non-null entry is a `Leaf` `makeLeaf` made, which `asLeaf` trusts,
        // so `.tupleof` must not let `@safe` code write one. The heap's code
        // reaches it through `leaves()`.
        @system MaskedArray!LeafEntry leaves_;
        size_t leafBytes_;
    }

    @disable this(this);

    /// The heap; `base` a multiple of `granule`.
    this(ulong base, ulong capacity, uint maxAllocations, ulong granule = 1)
    in (isPow2(granule), "the granule must be a power of two")
    in (base % granule == 0, "the base must lie on a granule")
    in (capacity / granule >= 1 && capacity / granule < uint.max, "1 .. 2^32 - 1 granules")
    in (capacity <= ulong.max - base, "the heap must fit in 64-bit offsets")
    in (maxAllocations >= 1 && maxAllocations < uint.max / 2, "1 .. 2^31 - 1 allocations")
    {
        // A constructor called again (`__ctor`) on an allocator that holds
        // books would pair them with another host, or leak them: halt.
        if (!nodes_.empty || !leaves.empty)
            assert(0, "TlsfHeap: constructed again while it holds books");
        base_ = base;
        granule_ = granule;
        shift_ = bsf(granule);
        capacity_ = cast(uint)(capacity >> shift_);
        maxAllocations_ = maxAllocations;
        nodes_ = hostMakeMasked!Node(books, size_t(maxAllocations) + 1);
        static if (dense)
            leaves = hostMakeMasked!uint(books, capacity_);
        else
            leaves = hostMakeMasked!LeafEntry(books, (size_t(capacity_) + leafSize - 1) >> leafBits);
        if (nodes_.empty || leaves.empty)
            assert(0, "out of host memory for the heap's books");
        reset();
    }

    static if (stateSize!HostAllocator)
    {
        /// ditto, with a host allocator that has state.
        this(HostAllocator host, ulong base, ulong capacity, uint maxAllocations, ulong granule = 1)
        {
            // A constructor called again (`__ctor`) on an allocator that holds
            // books would pair them with another host, or leak them: halt.
            if (!nodes_.empty || !leaves.empty)
                assert(0, "TlsfHeap: constructed again while it holds books");
            books = host; // the host the books come from (a plain value: no code runs)
            this(base, capacity, maxAllocations, granule);
        }
    }

    ~this()
    {
        static if (!dense)
            foreach (l; 0 .. leaves.length)
                if (auto leaf = leaves[l])
                {
                    // The one `Leaf` `makeLeaf` took from the host, as its
                    // bytes again (entries are only such leaves: `@system`).
                    leaves[l] = null;
                    freeRaw(books, (() @trusted => cast(void[]) (cast(Leaf*) leaf)[0 .. 1])());
                }
        // The books' own host (`@system`): the allocator they came from.
        disposeBooks(books, leaves);
        disposeBooks(books, nodes_);
    }

    /// Every offset is a multiple of the granule.
    ulong alignment() const @safe pure nothrow @nogc => granule_;

    /// `n` units, or the empty extent.
    E allocate(ulong n) @safe pure nothrow @nogc
    {
        // One unsigned compare for both bounds: `n == 0` makes `size - 1`
        // wrap, and so does an `n` within a granule of 2^64, whose rounding
        // sum wraps to below one granule (size 0). Both fail it.
        const size = (n + granule_ - 1) >> shift_;
        if (size - 1 >= capacity_ || allocations_ == maxAllocations_)
            return E.init;
        auto nodes = nodesView;
        uint bin;
        const index = findFree(nodes, bins_, cast(uint) size, bin);
        if (index == none)
            return E.init;
        const at = nodes[index].offset;
        if (!haveLeavesFor(at, cast(uint) size))
            return E.init;
        auto leaves = leavesView;
        takeFront(nodes, bins_, leaves, index, bin, cast(uint) size);
        ++allocations_;
        return E(base_ + (ulong(at) << shift_), n);
    }

    /// `n` units at a multiple of `a` (a power of two), wherever an aligned fit exists.
    E alignedAllocate(ulong n, ulong a) @safe pure nothrow @nogc
    in (isPow2(a), "the alignment must be a power of two")
    {
        if (a <= granule_)
            return allocate(n);
        if (n == 0 || allocations_ == maxAllocations_)
            return E.init;
        const last = (n - 1) >> shift_; // as in `allocate`: no sum to wrap
        if (last >= capacity_)
            return E.init;
        const size = cast(uint) last + 1;
        auto nodes = nodesView;
        // Quick: any range of `n + a - granule` units holds an aligned `n`.
        const slack = (a >> shift_) - 1;
        uint bin;
        uint index = slack <= capacity_ - size ? findFree(nodes, bins_, cast(uint)(size + slack), bin) : none;
        uint head;
        // The head fits by construction when the space is one stretch of
        // offsets (the constructor's bound); the check costs nothing here.
        if (index == none || !fitsAligned(index, size, a, head))
        {
            // Complete: every free range that could hold `n`, smallest class first.
            index = findAligned(size, a, head);
            if (index == none)
                return E.init;
        }
        const at = nodes[index].offset + head;
        if ((head && (!haveLeaf(at) || !haveLeaf(at - 1))) || !haveLeavesFor(at, size))
            return E.init;
        auto leaves = leavesView;
        if (head == 0)
            takeFront(nodes, bins_, leaves, index, binOf(nodes[index].size), size);
        else
            carve(index, head, size);
        ++allocations_;
        return E(base_ + (ulong(at) << shift_), n);
    }

    /// `n` rounded up to whole granules.
    ulong goodAllocSize(ulong n) const @safe pure nothrow @nogc
    {
        ulong r;
        return tryRoundUp(n, granule_, r) ? r : ulong.max; // past the offsets: no request fits
    }

    /**
    Returns `e`, coalescing it with free neighbours. `false` when `e` lies
    outside the heap or off a granule. In debug builds, also when its first or
    last granule bounds a free range (most double frees).
    */
    bool deallocate(E e) @safe pure nothrow @nogc
    {
        // In the heap and on a granule (one unsigned compare for both ends);
        // the empty extent fails the length test and succeeds there.
        const at = e.offset - base_, size = ulong(capacity_) << shift_;
        if (at >= size || e.length - 1 >= size - at || at & (granule_ - 1))
            return e.length == 0;
        const g = cast(uint)(at >> shift_);
        // `e.length <= size - at`, and the heap's size is a multiple of the
        // granule no larger than `2^64 - granule`: the sum cannot wrap.
        const s = cast(uint)((e.length + granule_ - 1) >> shift_);
        auto leaves = leavesView;
        static if (!dense)
        {
            // Every extent this heap handed out has the leaves of its first
            // and last granule (they bounded the free range it came from, or
            // `haveLeavesFor` made them), and the free writes only there and
            // into its free neighbours' boundaries, whose leaves exist. An
            // extent in a leaf never made is foreign: refused, not written
            // through a null leaf.
            if (leaves[g >> leafBits] is null || leaves[(g + s - 1) >> leafBits] is null)
                return false;
        }
        debug if (entry(leaves, g) != 0 || entry(leaves, g + s - 1) != 0)
            return false;
        auto nodes = nodesView;
        release(nodes, bins_, leaves, g, s);
        return true;
    }

    /// Everything returned.
    bool deallocateAll() @safe pure nothrow @nogc
    {
        reset();
        return true;
    }

    /// Whether `e` lies in the heap.
    Ternary owns(E e) const @safe pure nothrow @nogc => Ternary(inHeap(e));

    /// Grows `e` in place, into a free right neighbour.
    bool expand(ref E e, ulong delta) @safe pure nothrow @nogc
    {
        if (delta == 0)
            return true;
        if (!inHeap(e) || delta > ulong.max - e.length)
            return false;
        const g = cast(uint)((e.offset - base_) >> shift_);
        const have = cast(uint) granulesOf(e.length, shift_);
        const want = granulesOf(e.length + delta, shift_);
        if (want > have)
        {
            if (want > capacity_ - g)
                return false;
            auto nodes = nodesView;
            auto leaves = leavesView;
            const r = g + have < capacity_ ? entry(leaves, g + have) : 0;
            const need = cast(uint)(want - have);
            if (r == 0 || nodes[r - 1].size < need || !haveLeavesFor(g, cast(uint) want))
                return false;
            leaves = leavesView; // `haveLeavesFor` may have made a leaf
            takeFront(nodes, bins_, leaves, r - 1, binOf(nodes[r - 1].size), need);
        }
        e.length += delta;
        return true;
    }

    /// `yes` iff nothing is allocated.
    Ternary empty() const @safe pure nothrow @nogc => Ternary(allocations_ == 0);

    /// The whole heap, if nothing is allocated.
    E allocateAll() @safe pure nothrow @nogc
        => allocations_ == 0 ? allocate(ulong(capacity_) << shift_) : E.init;

    /// Free units (in all free ranges together).
    ulong available() const @safe pure nothrow @nogc => freeGranules_ << shift_;

    /// Live extents, and the most there may be.
    uint allocations() const @safe pure nothrow @nogc => allocations_;
    /// ditto
    uint maxAllocations() const @safe pure nothrow @nogc => maxAllocations_;

    /// The largest free range, in units (a scan of the top non-empty class).
    ulong largestFree() const @safe pure nothrow @nogc
    {
        if (bins_.usedTop == 0)
            return 0;
        const top = bsr(bins_.usedTop);
        const leaf = bsr(bins_.usedLeaf[top & 31]);
        uint best;
        for (uint i = bins_.heads[(top * binsPerTop + leaf) & binSlotMask]; i != none; i = nodes_[i].next)
            if (nodes_[i].size > best)
                best = nodes_[i].size;
        return ulong(best) << shift_;
    }

    /// Host memory the books hold now, in bytes: the node pool, the leaf
    /// directory and the leaves made so far (the struct itself aside).
    size_t bookkeepingBytes() const @safe pure nothrow @nogc
        => nodes_.length * Node.sizeof + leaves.length * LeafEntry.sizeof + leafBytes_;

private:
    enum uint none = uint.max;
    enum uint subBins = 1u << subBinBits, subBinMask = subBins - 1;
    enum uint binsPerTop = subBins;
    enum uint topBinCount = 33 - subBinBits;
    enum uint binCount = topBinCount * binsPerTop;
    enum uint binSlots = 32 * binsPerTop, binSlotMask = binSlots - 1; // a power of two: indices masked


    static struct Node
    {
        uint offset, size;   // granules
        uint previous = none, next = none;
    }

    // The classes: a list head each, and which are non-empty, two levels.
    static struct Bins
    {
        uint usedTop;
        uint[32] usedLeaf;
        uint[binSlots] heads = none;
    }

    alias Nodes = MaskedView!Node;


    // The books' views, for the hot paths. `@trusted`: the heap owns both
    // arrays from its constructor to its destructor, disposes them nowhere
    // else, and keeps every view in a local of one call; these are private,
    // so no caller can hold a view past the heap.
    pragma(inline, true)
    Nodes nodesView() return scope @trusted pure nothrow @nogc => nodes_.view;
    /// ditto
    pragma(inline, true)
    Leaves leavesView() return scope @trusted pure nothrow @nogc => leaves_.view;

    pragma(inline, true)
    ref inout(MaskedArray!Node) nodes_() inout return @trusted pure nothrow @nogc => nodes__;

    // The leaf table, for the heap's own code. `@trusted`: private, so no
    // reference reaches a caller, and its writers keep the entries as above.
    pragma(inline, true)
    ref inout(MaskedArray!LeafEntry) leaves() inout return @trusted pure nothrow @nogc => leaves_;

    // `e` within the heap, with no sum that a foreign extent could wrap.
    pragma(inline, true)
    bool inHeap(E e) const @safe pure nothrow @nogc
    {
        const at = e.offset - base_, size = ulong(capacity_) << shift_;
        return e.length && e.offset >= base_ && at < size && e.length <= size - at;
    }

    // The class whose sizes are all <= `size` and the largest such: C++
    // `size_to_bin_round_down`.
    pragma(inline, true)
    static uint binOf(uint size) @safe pure nothrow @nogc
    {
        if (size < subBins)
            return size;
        const e = bsr(size) - subBinBits;
        return ((e + 1) << subBinBits) | ((size >> e) & subBinMask);
    }

    pragma(inline, true)
    static uint lowestSetFrom(uint bits, uint first) @safe pure nothrow @nogc
    {
        if (first >= 32)
            return none;
        bits &= ~0u << first;
        return bits == 0 ? none : bsf(bits);
    }

    // ── the boundary table ─────────────────────────────────────────────────
    //
    // The hot paths take the node pool and the table by `ref` to copies of
    // the fields held in locals: the compiler then keeps their pointers in
    // registers instead of reloading them after every store that might
    // alias the heap's own fields.

    pragma(inline, true)
    static uint entry(ref Leaves leaves, uint g) @safe pure nothrow @nogc
    {
        static if (dense)
            return leaves[g];
        else
        {
            const leaf = leaves[g >> leafBits];
            return leaf is null ? 0 : asLeaf(leaf)[g & leafMask];
        }
    }

    pragma(inline, true)
    static void setEntry(ref Leaves leaves, uint g, uint value) @safe pure nothrow @nogc
    {
        static if (dense)
            leaves[g] = value;
        else
            asLeaf(leaves[g >> leafBits])[g & leafMask] = value;
    }

    static if (!dense)
    {
        // A leaf entry as the `Leaf` it is. `@trusted`: every non-null entry
        // is a `Leaf` `makeLeaf` made, freed only by the destructor (the
        // table is `@system`). A null entry halts: a `Leaf` is larger than
        // the guard page, so its null dereference is no guaranteed fault.
        // No path reaches one for an extent the heap handed out; one that
        // does (books corrupted through `.tupleof`) stops here.
        pragma(inline, true)
        static ref Leaf asLeaf(const void* leaf) @trusted pure nothrow @nogc
        {
            if (leaf is null)
                assert(0, "TlsfHeap: a boundary in a leaf never made");
            return *cast(Leaf*) leaf;
        }
    }

    // Whether granule `g`'s leaf exists, made now if need be.
    pragma(inline, true)
    bool haveLeaf(uint g) @safe pure nothrow @nogc
    {
        static if (dense)
            return true;
        else
            return leaves[g >> leafBits] !is null || makeLeaf(g >> leafBits);
    }

    // The leaves a used range `[at, at + size)` may need for its boundaries
    // once it is free: its last granule's and the next one's. (Its first
    // granule's exists: it bounded the free range it came from, so a range
    // that ends in its first granule's leaf needs nothing.)
    pragma(inline, true)
    bool haveLeavesFor(uint at, uint size) @safe pure nothrow @nogc
    {
        static if (dense)
            return true;
        else
            return ((at ^ (at + size)) >> leafBits) == 0
                || (haveLeaf(at + size - 1) && (at + size >= capacity_ || haveLeaf(at + size)));
    }

    static if (!dense)
    bool makeLeaf(size_t l) @safe pure nothrow @nogc
    {
        auto block = hostMake!Leaf(books, 1);
        if (block.length != 1)
            return false; // out of memory, or a host that handed out less than a leaf
        leaves[l] = cast(void*) &block[0];
        leafBytes_ += Leaf.sizeof;
        return true;
    }

    // Marks node `index`'s first and last granule.
    pragma(inline, true)
    static void bound(ref Nodes nodes, ref Leaves leaves, uint index) @safe pure nothrow @nogc
    {
        const n = nodes[index];
        setEntry(leaves, n.offset, index + 1);
        setEntry(leaves, n.offset + n.size - 1, index + 1);
    }

    // ── the node pool and the bins ─────────────────────────────────────────

    pragma(inline, true)
    uint acquireNode(ref Nodes nodes) @safe pure nothrow @nogc
    {
        const index = spare_;
        debug assert(index != none, "more free ranges than live ones plus one");
        spare_ = nodes[index].next;
        return index;
    }

    pragma(inline, true)
    void releaseNode(ref Nodes nodes, uint index) @safe pure nothrow @nogc
    {
        nodes[index].next = spare_;
        spare_ = index;
    }

    // Files node `index` at the head of class `bin`'s list.
    pragma(inline, true)
    static void link(ref Nodes nodes, ref Bins bins, uint index, uint bin) @safe pure nothrow @nogc
    {
        const head = bins.heads[bin & binSlotMask];
        nodes[index].previous = none;
        nodes[index].next = head;
        bins.heads[bin & binSlotMask] = index;
        if (head != none)
            nodes[head].previous = index;
        else
        {
            // The class was empty: it is not any more.
            bins.usedLeaf[(bin / binsPerTop) & 31] |= 1u << (bin % binsPerTop);
            bins.usedTop |= 1u << (bin / binsPerTop);
        }
    }

    // Takes node `index` off class `bin`'s list.
    pragma(inline, true)
    static void unlink(ref Nodes nodes, ref Bins bins, uint index, uint bin) @safe pure nothrow @nogc
    {
        const previous = nodes[index].previous, next = nodes[index].next;
        if (next != none)
            nodes[next].previous = previous;
        if (previous != none)
            nodes[previous].next = next;
        else
        {
            bins.heads[bin & binSlotMask] = next;
            if (next == none)
            {
                const top = bin / binsPerTop;
                bins.usedLeaf[top & 31] &= ~(1u << (bin % binsPerTop));
                if (bins.usedLeaf[top & 31] == 0)
                    bins.usedTop &= ~(1u << top);
            }
        }
    }

    // Node `index`, whose size was in class `from` and is now in class `to`,
    // refiled. A node that heads its list and stays in its class is left
    // where it is: taking it off and filing it at the head again, as the C++
    // allocator does, would leave every list as it is.
    pragma(inline, true)
    static void refile(ref Nodes nodes, ref Bins bins, uint index, uint from, uint to) @safe pure nothrow @nogc
    {
        if (from == to && bins.heads[from & binSlotMask] == index)
            return;
        unlink(nodes, bins, index, from);
        link(nodes, bins, index, to);
    }

    // As `refile`, given the node's new size: a size still within class
    // `from`'s bounds needs no `binOf` (two compares against a table).
    pragma(inline, true)
    static void refileSized(ref Nodes nodes, ref Bins bins, uint index, uint from, uint size) @safe pure nothrow @nogc
    {
        if (size >= binFloor[from & binSlotMask] && size < binFloor[(from + 1) & binSlotMask])
        {
            if (bins.heads[from & binSlotMask] == index)
                return;
            unlink(nodes, bins, index, from);
            link(nodes, bins, index, from);
        }
        else
        {
            unlink(nodes, bins, index, from);
            link(nodes, bins, index, binOf(size));
        }
    }

    // The smallest size of each class: class `c` holds the sizes
    // `[binFloor[c], binFloor[c + 1])`; past the last class, `uint.max`.
    static immutable uint[binSlots] binFloor = () {
        uint[binSlots] f;
        foreach (b; 0 .. binSlots)
        {
            if (b < subBins)
                f[b] = b;
            else
            {
                const e = (b >> subBinBits) - 1;
                const floor = ulong(subBins | (b & subBinMask)) << e;
                f[b] = b < binCount && floor < uint.max ? cast(uint) floor : uint.max;
            }
        }
        return f;
    }();

    void reset() @safe pure nothrow @nogc
    {
        if (nodes_.empty)
            return;
        allocations_ = 0;
        bins_ = Bins.init;
        static if (dense)
            leaves.fill(0);
        else
            foreach (l; 0 .. leaves.length)
                if (auto leaf = leaves[l])
                    asLeaf(leaf)[] = 0;
        spare_ = none;
        auto nodes = nodesView;
        foreach_reverse (uint i; 0 .. cast(uint) nodes_.length)
        {
            nodes[i] = Node.init;
            releaseNode(nodes, i);
        }
        if (!haveLeaf(0) || !haveLeaf(capacity_ - 1))
            assert(0, "out of host memory for the heap's first leaves");
        auto leaves = leavesView;
        const index = acquireNode(nodes);
        nodes[index] = Node(0, capacity_);
        bound(nodes, leaves, index);
        link(nodes, bins_, index, binOf(capacity_));
        freeGranules_ = capacity_;
    }

    // A free node of at least `size` granules: C++ `allocate`'s search, the
    // class `size` rounds down to first, then the next non-empty one.
    pragma(inline, true)
    static uint findFree(ref Nodes nodes, ref Bins bins, uint size, out uint bin) @safe pure nothrow @nogc
    {
        const approximate = binOf(size);
        uint index = bins.heads[approximate & binSlotMask];
        while (index != none && nodes[index].size < size)
            index = nodes[index].next;
        bin = approximate;
        if (index != none)
            return index;
        const minimum = approximate + 1;
        uint top = minimum / binsPerTop;
        uint leaf = none;
        if (top < topBinCount)
            leaf = lowestSetFrom(bins.usedLeaf[top & 31], minimum % binsPerTop);
        if (leaf == none)
        {
            top = lowestSetFrom(bins.usedTop, top + 1);
            if (top == none)
                return none;
            leaf = bsf(bins.usedLeaf[top & 31]);
        }
        bin = top * binsPerTop + leaf;
        return bins.heads[bin & binSlotMask];
    }

    // Whether free node `index` holds `size` granules at a multiple of `a`;
    // the granules before that multiple in `head`. The padding is computed
    // and compared in 64 bits, and narrowed only once it is known to fit
    // (a padding of 2^32 granules must not truncate to 0), and a multiple
    // past the last offset is no fit.
    bool fitsAligned(uint index, uint size, ulong a, out uint head) const @safe pure nothrow @nogc
    {
        const node = nodes_[index];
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
        foreach (bin; binOf(size) .. binCount)
        {
            if (!(bins_.usedLeaf[(bin / binsPerTop) & 31] >> (bin % binsPerTop) & 1))
                continue;
            for (uint i = bins_.heads[bin & binSlotMask]; i != none; i = nodes_[i].next)
                if (fitsAligned(i, size, a, head))
                    return i;
        }
        return none;
    }

    // Takes the first `size` granules of free node `index`, filed in class
    // `from` (the caller counts the allocation, if it is one).
    pragma(inline, true)
    void takeFront(ref Nodes nodes, ref Bins bins, ref Leaves leaves, uint index, uint from, uint size)
        @safe pure nothrow @nogc
    {
        const at = nodes[index].offset, had = nodes[index].size;
        debug assert(had >= size);
        setEntry(leaves, at, 0);
        if (had == size)
        {
            setEntry(leaves, at + size - 1, 0);
            unlink(nodes, bins, index, from);
            releaseNode(nodes, index);
        }
        else
        {
            nodes[index].offset = at + size;
            nodes[index].size = had - size;
            setEntry(leaves, at + size, index + 1);
            refileSized(nodes, bins, index, from, had - size);
        }
        freeGranules_ -= size;
    }

    // Takes `size` granules `head` granules into free node `index`: the head
    // and the tail stay free.
    void carve(uint index, uint head, uint size) @safe pure nothrow @nogc
    {
        assert(head != 0);
        auto nodes = nodesView;
        auto leaves = leavesView;
        const n = nodes[index];
        unlink(nodes, bins_, index, binOf(n.size));
        const tail = n.size - head - size;
        setEntry(leaves, n.offset + n.size - 1, 0);
        nodes[index].size = head;
        bound(nodes, leaves, index);
        link(nodes, bins_, index, binOf(head));
        if (tail)
        {
            const r = acquireNode(nodes);
            nodes[r] = Node(n.offset + head + size, tail);
            bound(nodes, leaves, r);
            link(nodes, bins_, r, binOf(tail));
        }
        freeGranules_ -= size;
    }

    // Frees `[g, g + s)`, coalescing with free neighbours.
    pragma(inline, true)
    void release(ref Nodes nodes, ref Bins bins, ref Leaves leaves, uint g, uint s) @safe pure nothrow @nogc
    {
        const left = g > 0 ? entry(leaves, g - 1) : 0;
        const right = g + s < capacity_ ? entry(leaves, g + s) : 0;
        if (left)
        {
            const l = left - 1;
            const had = nodes[l].size;
            uint size = had + s;
            if (had > 1)
                setEntry(leaves, g - 1, 0);
            if (right)
            {
                // Both: the left node takes the right one's range too.
                const r = right - 1;
                const rightSize = nodes[r].size;
                unlink(nodes, bins, r, binOf(rightSize));
                if (rightSize > 1)
                    setEntry(leaves, g + s, 0);
                size += rightSize;
                releaseNode(nodes, r);
            }
            nodes[l].size = size;
            setEntry(leaves, nodes[l].offset + size - 1, left);
            refileSized(nodes, bins, l, binOf(had), size);
        }
        else if (right)
        {
            const r = right - 1;
            const had = nodes[r].size;
            if (had > 1)
                setEntry(leaves, g + s, 0);
            nodes[r].offset = g;
            nodes[r].size = had + s;
            setEntry(leaves, g, right);
            refileSized(nodes, bins, r, binOf(had), had + s);
        }
        else
        {
            // A free range of its own: `link` sets the list fields.
            const index = acquireNode(nodes);
            nodes[index].offset = g;
            nodes[index].size = s;
            setEntry(leaves, g, index + 1);
            setEntry(leaves, g + s - 1, index + 1);
            link(nodes, bins, index, binOf(s));
        }
        --allocations_;
        freeGranules_ += s;
    }
}

///
@("tlsfHeap.basics")
@safe pure nothrow @nogc
unittest
{
    // A 256 MiB GPU heap in 16-byte granules.
    auto heap = TlsfHeap!Bytes(0, 256 << 20, 1024, 16);
    const a = heap.allocate(100);
    const b = heap.allocate(4096);
    assert(a == Extent!Bytes(0, 100) && b.offset == 112);
    assert(heap.goodAllocSize(100) == 112);
    assert(heap.available == (256 << 20) - 112 - 4096);
    assert(heap.deallocate(a));
    debug assert(!heap.deallocate(a));                  // its first granule bounds a free range now
    assert(!heap.deallocate(Extent!Bytes(1 << 30, 1))); // not ours
    assert(heap.deallocate(b));
    assert(heap.empty == Ternary.yes && heap.largestFree == 256 << 20); // coalesced
}

@("tlsfHeap.alignedAllocateIsComplete")
@safe pure nothrow @nogc
unittest
{
    // 48 granules of 256 B, full, then one free range [4 KiB, 8 KiB): exactly
    // an aligned 4 KiB, which the quick search for n + a - granule cannot find.
    auto heap = TlsfHeap!Bytes(0, 12 << 10, 8, 256);
    const a = heap.allocate(4096);
    const b = heap.allocate(4096);
    const full = heap.allocate(4096);
    assert(!heap.allocate(1));
    assert(b.offset == 4096);
    assert(heap.deallocate(b));
    const c = heap.alignedAllocate(4096, 4096);
    assert(c.offset == 4096 && c.length == 4096);
    // An aligned fit with free padding on both sides.
    assert(heap.deallocate(c) && heap.deallocate(a) && heap.deallocate(full));
    const d = heap.allocate(256);                       // [0, 256)
    auto e = heap.alignedAllocate(1000, 1024);          // [1024, 2048), padding stays free
    assert(e.offset == 1024 && heap.allocate(512).offset == 256);
    assert(heap.expand(e, 1000) && e.length == 2000);
    assert(heap.available == (12 << 10) - 256 - 512 - 2048);
    assert(heap.deallocate(e) && heap.deallocate(d));
}

@("tlsfHeap.maxAllocationsAndBookkeeping")
@safe pure nothrow @nogc
unittest
{
    auto slots = TlsfHeap!Slots(0, 100, 3);
    assert(slots.allocate(1) && slots.allocate(1) && slots.allocate(1));
    assert(!slots.allocate(1)); // the cap, not the space
    assert(slots.available == 97);
    // Four 16-byte nodes, and a dense table of 128 4-byte entries (both
    // rounded up to a power of two: their indices are masked).
    assert(slots.bookkeepingBytes == 4 * 16 + 128 * 4);
    // A cap that is itself a power of two: the pool holds `cap + 1` nodes,
    // rounded up, so it doubles (RAL15's formula says so).
    auto four = TlsfHeap!Slots(0, 100, 4);
    assert(four.bookkeepingBytes == 8 * 16 + 128 * 4);
    auto seven = TlsfHeap!Slots(0, 128, 7);
    assert(seven.bookkeepingBytes == 8 * 16 + 128 * 4);
    // Paged: a directory of one leaf, and the leaf of 4,096 entries.
    auto paged = TlsfHeap!(Slots, Mallocator, 3, 12)(0, 100, 3);
    assert(paged.bookkeepingBytes == 4 * 16 + (void*).sizeof + 4096 * 4);
}

@("tlsfHeap.paged.leavesFollowTheSpaceInUse")
@safe pure nothrow @nogc
unittest
{
    // 2^20 granules in leaves of 2^12: the first and the last leaf to start.
    auto heap = TlsfHeap!(Bytes, Mallocator, 3, 12)(0, 16UL << 20, 1000, 16);
    const start = heap.bookkeepingBytes;
    foreach (_; 0 .. 100)
        assert(heap.allocate(64));
    assert(heap.bookkeepingBytes == start); // 400 granules: still the first leaf
    auto big = heap.allocate(1 << 20);      // ends in leaf 16
    assert(heap.bookkeepingBytes == start + 4096 * 4);
    assert(heap.deallocate(big));
}

@("tlsfHeap.hugeRequestsNeverWrap")
@safe pure nothrow @nogc
unittest
{
    // `(n + 15) >> 4` is 0 for `n` near `ulong.max`; `alignedAllocate` had
    // no `size - 1` test to catch it.
    auto heap = TlsfHeap!Bytes(0, 1024, 16, 16);
    foreach (n; [ulong.max, ulong.max - 14, 1UL << 63, 1025])
    {
        assert(!heap.allocate(n));
        assert(!heap.alignedAllocate(n, 64));
        assert(!heap.alignedAllocate(n, 1UL << 63));
    }
    assert(heap.empty == Ternary.yes && heap.available == 1024);
    auto a = heap.allocate(16);
    assert(!heap.expand(a, ulong.max) && !heap.expand(a, ulong.max - 15));
    assert(a.length == 16 && heap.allocate(16).offset == 16);
}

@("tlsfHeap.alignedPaddingPast32Bits")
@safe pure nothrow @nogc
unittest
{
    // At base 2^32, the next multiple of 2^33 is 2^32 granules away: a
    // padding narrowed to 32 bits first would be 0, and the base returned
    // misaligned. No fit exists in 1,024 units.
    auto heap = TlsfHeap!Bytes(1UL << 32, 1024, 16, 1);
    assert(!heap.alignedAllocate(1, 1UL << 33));
    assert(heap.alignedAllocate(1, 1UL << 32) == Extent!Bytes(1UL << 32, 1));
    // Near the top of the offsets the multiple would lie past 2^64.
    auto top = TlsfHeap!Bytes(ulong.max - 4095, 2048, 16, 256);
    assert(!top.alignedAllocate(1, 1UL << 63));
    assert(top.alignedAllocate(1, 1024).offset % 1024 == 0);
}

@("tlsfHeap.paged.leafExhaustion")
@safe pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    // RAL15's paged failure condition: the host refuses a leaf a request's
    // boundaries need. The request fails though a free range holds it and
    // the cap is not reached, and nothing changes.
    static struct Rationed
    {
        enum uint alignment = 16;
        uint left;
        void[] allocate(size_t n) pure nothrow @nogc @trusted
        {
            if (left == 0)
                return null;
            --left;
            return Mallocator.instance.allocate(n);
        }
        // `@trusted`: it frees only what its `allocate` handed out (the test vouches);
        // a host whose free is `@system` makes the heap's destructor `@system`.
        bool deallocate(void[] b) pure nothrow @nogc @trusted => Mallocator.instance.deallocate(b);
    }

    // 256 granules in leaves of 16: the books, the directory and the first
    // and last leaves take the four allocations the host allows.
    auto heap = TlsfHeap!(Slots, Rationed, 3, 4)(Rationed(4), 0, 256, 8);
    assert(heap.books.left == 0);  // `host` is `@system`: the module's own accessor
    assert(!heap.allocate(100));            // its end needs leaf 6: refused
    assert(heap.available == 256 && heap.allocations == 0 && heap.largestFree == 256);
    assert(heap.allocate(8) == Extent!Slots(0, 8)); // within leaf 0: no leaf needed
    heap.books.left = 1;
    assert(heap.allocate(100).offset == 8); // the leaf granted
}

@("tlsfHeap.paged.foreignExtentInAnUnmadeLeaf")
@safe pure nothrow @nogc
unittest
{
    // Gemini's sequence: a paged heap makes its first and last leaves only;
    // freeing an extent that lies in a middle leaf, which it never handed
    // out, must not write through that leaf's null entry. Refused instead.
    auto heap = TlsfHeap!(Bytes, Mallocator, 3, 12)(0, 3UL << 12, 8, 1);
    const books = heap.bookkeepingBytes;
    assert(!heap.deallocate(Extent!Bytes((1UL << 12) + 0x100, 1)));
    assert(!heap.deallocate(Extent!Bytes((1UL << 12) - 1, 2)));  // its last granule's leaf: unmade
    assert(heap.bookkeepingBytes == books && heap.available == 3UL << 12);
    // The heap is intact: a request across the middle leaf makes it.
    auto a = heap.allocate(5000);
    assert(a && heap.deallocate(a) && heap.empty == Ternary.yes && heap.available == 3UL << 12);
}
