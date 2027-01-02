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
    first and the last granule of every free range hold its node, the first
    granule of every live extent its size; every other entry is empty, and
    the table is kept exact. Freeing `[g, g + s)` reads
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
where it does (`traces_test.d` checks this on 2.5 million operations).

`allocate` is complete: it fails only when no free range is large enough (or
`maxAllocations` ranges are live, or the host is out of memory for a leaf).
`alignedAllocate` is complete too: when the quick search for `n + a -
granule` units finds nothing, it looks at every free range that could hold
`n` for an aligned fit.

The boundary table also names the live extents: the first granule of each
holds its size in granules, with the top bit set. A free compares that entry
with the extent it was given, so `deallocate` refuses every extent that is not
live, in every build mode and at the cost of one compare: a second free, one
whose range has merged with its neighbours since, one this heap never handed
out. Only a stale copy of an extent whose units were handed out again, at the
same offset and in the same number of granules, looks like the live one.
*/
module sparkles.range_alloc.tlsf_heap;

import core.bitop : bsf, bsr;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.mallocator : Mallocator;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.host;

/**
`capacity` units from `base`, in granules of `granule` units (a power of
two: every extent starts on one and occupies whole ones), at most
`maxAllocations` extents live. `subBinBits` sets the bins' precision: `2^n`
classes per power of two (3 is the C++ original's). The boundary table's
leaves hold `2^leafBits` granules each; `leafBits = 0` makes it one dense
array of an entry per granule, made with the heap.

An entry has 32 bits, one of which marks a live extent, so the heap has a
limit: its granules and `maxAllocations` together stay below 2^31 - 1
($(LREF fits)). A larger space needs a coarser granule. Asking for more is an
error of the program, and the constructor halts.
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

        BusyMark busy_;
        RetirementMark mark_;
        Bins bins_;
        // `@system`, as `leaves_`: made from `host`, returned to it; reached
        // through `nodes_()` (and `nodesView`).
        @system MaskedArray!Node nodes__;
        uint spare_ = none;   // the pool's unused nodes, linked through `next`

        // granule -> the free node it bounds, `live | size` at the first
        // granule of a live extent, or 0; paged or dense.
        // `@system` (`-preview=systemVariables`): in a paged heap every
        // non-null entry is a `Leaf` `makeLeaf` made, which `asLeaf` trusts,
        // so `.tupleof` must not let `@safe` code write one. The heap's code
        // reaches it through `leaves()`.
        @system MaskedArray!LeafEntry leaves_;
        size_t leafBytes_;
    }

    @disable this(this);

    /// Whether a heap may have so many granules (`capacity / granule`) and
    /// extents live at once: at least one of each, together below 2^31 - 1.
    static bool fits(ulong granules, ulong maxAllocations) @safe pure nothrow @nogc
    {
        enum ulong limit = live - 1;
        return granules && maxAllocations && granules < limit && maxAllocations < limit - granules;
    }

    /// The heap; `base` a multiple of `granule`.
    this(ulong base, ulong capacity, uint maxAllocations, ulong granule = 1)
    in (isPow2(granule), "the granule must be a power of two")
    in (base % granule == 0, "the base must lie on a granule")
    in (capacity <= ulong.max - base, "the heap must fit in 64-bit offsets")
    {
        // In every build: beyond it, granules and nodes would share an entry.
        if (!fits(capacity / granule, maxAllocations))
            assert(0, "TlsfHeap: at least a granule and an allocation, and together below 2^31 - 1");
        // A constructor called again (`__ctor`) on an allocator that holds
        // books would pair them with another host, or leak them: halt.
        if (!nodes_.empty || !leaves.empty)
            assert(0, "TlsfHeap: constructed again while it holds books");
        scope (failure)
            dispose(); // a host that throws midway: no destructor runs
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
        dispose();
    }

    private void dispose()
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
    ulong alignment() const @safe pure nothrow @nogc
    {
        busy_.check();
        return granule_;
    }

    // What may make a leaf of a paged table has its host allocator's
    // attributes, inferred.

    /// `n` units, or the empty extent.
    E allocate(ulong n)
    {
        // One unsigned compare for both bounds: `n == 0` makes `size - 1`
        // wrap, and so does an `n` within a granule of 2^64, whose rounding
        // sum wraps to below one granule (size 0). Both fail it.
        // The busy mark's top bit, set while a call runs over the heap, makes
        // the count exceed any cap: one compare for both.
        const size = (n + granule_ - 1) >> shift_;
        if (size - 1 >= capacity_ || (allocations_ | busy_.word_) >= maxAllocations_)
            return refused;
        auto nodes = nodesView;
        uint bin;
        const index = findFree(nodes, bins_, cast(uint) size, bin);
        if (index == none)
            return E.init;
        const at = nodes[index].offset;
        if (!haveLeavesFor(at, cast(uint) size))
            return E.init;
        auto leaves = leavesView;
        takeFront(nodes, bins_, leaves, index, bin, cast(uint) size, live | cast(uint) size);
        ++allocations_;
        return E(base_ + (ulong(at) << shift_), n);
    }

    /// `n` units at a multiple of `a` (a power of two), wherever an aligned fit exists.
    E alignedAllocate(ulong n, ulong a)
    in (isPow2(a), "the alignment must be a power of two")
    {
        if (a <= granule_)
            return allocate(n);
        busy_.check();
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
            takeFront(nodes, bins_, leaves, index, binOf(nodes[index].size), size, live | size);
        else
            carve(index, head, size);
        ++allocations_;
        return E(base_ + (ulong(at) << shift_), n);
    }

    /// `n` rounded up to whole granules.
    ulong goodAllocSize(ulong n) const @safe pure nothrow @nogc
    {
        ulong r;
        busy_.check();
        return tryRoundUp(n, granule_, r) ? r : ulong.max; // past the offsets: no request fits
    }

    /// Returns `e`, coalescing it with free neighbours. `false`, and nothing
    /// changed, when `e` is not live.
    bool deallocate(E e) @safe pure nothrow @nogc
    {
        // The offset rotated, not shifted: one off the granule, or below the
        // base, becomes a granule past the heap. So does any granule while
        // the busy mark's top bit is set.
        const g = granuleOf(e.offset - base_);
        if ((g | busy_.word_) >= capacity_)
            return refusedFree(e);
        // A length within a granule of 2^64 wraps to 0 granules, which no
        // live entry holds. An entry of no live extent, 0 or a free node,
        // equals only an `s` of 2^64 - 2^31 and more (one-unit granules): its
        // end lies past the heap, for `g` and a node together are below 2^31
        // (the constructor's bound), so the sum does not wrap back into it.
        const s = (e.length + granule_ - 1) >> shift_;
        auto leaves = leavesView;
        if (ulong(entry(leaves, cast(uint) g)) - live != s)
            return refusedFree(e); // the empty extent too, whose free succeeds
        const end = g + s;
        uint right;
        if (end < capacity_)
            right = entry(leaves, cast(uint) end);
        else if (end != capacity_)
            return refusedFree(e);
        auto nodes = nodesView;
        release(nodes, bins_, leaves, cast(uint) g, cast(uint) s, right);
        return true;
    }

    /// Whether `e` is live: handed out, and not returned since.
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

    /// Everything returned; `false`, and nothing changed, while a retiring
    /// allocator has extents of this heap outstanding.
    bool deallocateAll()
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

    /// Whether `e` lies in the heap.
    Ternary owns(E e) const @safe pure nothrow @nogc
    {
        busy_.check();
        return Ternary(inHeap(e));
    }

    /// The heap's space.
    E space() const @safe pure nothrow @nogc
    {
        busy_.check();
        return E(base_, ulong(capacity_) << shift_);
    }

    /// Grows `e` in place, into a free right neighbour. An extent that is
    /// not live does not grow.
    bool expand(ref E e, ulong delta)
    {
        busy_.check();
        if (!e.length)
            return delta == 0;
        if (!liveHere(e) || delta > ulong.max - e.length)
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
            if (!isFree(r) || nodes[r].size < need || !haveLeavesFor(g, cast(uint) want))
                return false;
            leaves = leavesView; // `haveLeavesFor` may have made a leaf
            takeFront(nodes, bins_, leaves, r, binOf(nodes[r].size), need, 0);
            setEntry(leaves, g, live | cast(uint) want);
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
    E allocateAll()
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

    /// The largest free range, in units (a scan of the top non-empty class).
    ulong largestFree() const @safe pure nothrow @nogc
    {
        busy_.check();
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
    {
        busy_.check();
        return nodes_.length * Node.sizeof + leaves.length * LeafEntry.sizeof + leafBytes_;
    }

private:
    // A node is named by 1 to the pool's length, in the lists and in the
    // boundary table alike, and the pool's mask maps the last one to slot 0;
    // 0 names none.
    enum uint none = 0;
    enum uint live = 0x8000_0000; // in a live extent's entry, above its size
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

    // The ends of the two hot paths that hand out or take back nothing: a
    // call from a hook halts here, before anything has changed.
    pragma(inline, false)
    E refused() const @safe pure nothrow @nogc
    {
        busy_.check();
        return E.init;
    }

    pragma(inline, false)
    bool refusedFree(E e) const @safe pure nothrow @nogc
    {
        busy_.check();
        return e.length == 0;
    }

    // `deallocate`'s test, for `isLive` and `expand`.
    bool liveHere(E e) const @trusted pure nothrow @nogc
    {
        // `@trusted`: `leavesView` borrows a mutable view, only read here.
        const g = granuleOf(e.offset - base_);
        if (g >= capacity_)
            return false;
        auto table = (cast() this).leavesView;
        const held = entry(table, cast(uint) g);
        return held >= live && held - live == (e.length + granule_ - 1) >> shift_;
    }

    // `at` rotated right by the granule's bits: the granule it starts, or one
    // past the heap when it starts none. (`core.bitop.ror` asserts its count.)
    pragma(inline, true)
    ulong granuleOf(ulong at) const @safe pure nothrow @nogc
        => at >> shift_ | at << (-cast(int) shift_ & 63);

    // Whether entry `r` names a free range's node: not 0, and no live extent.
    pragma(inline, true)
    static bool isFree(uint r) @safe pure nothrow @nogc => cast(int) r > 0;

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
        // `size >> e` is the sub-bin with the bit above it, which counts one
        // power of two more: `((e + 1) << subBinBits) | subBin`, in one sum.
        const e = bsr(size) - subBinBits;
        return (e << subBinBits) + (size >> e);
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
    bool haveLeaf(uint g)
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
    bool haveLeavesFor(uint at, uint size)
    {
        static if (dense)
            return true;
        else
            return ((at ^ (at + size)) >> leafBits) == 0
                || (haveLeaf(at + size - 1) && (at + size >= capacity_ || haveLeaf(at + size)));
    }

    static if (!dense)
    bool makeLeaf(size_t l)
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
        setEntry(leaves, n.offset, index);
        setEntry(leaves, n.offset + n.size - 1, index);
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
            const head = bins.heads[from & binSlotMask];
            if (head == index)
                return;
            // To the front of its own list, which has a head before it.
            const previous = nodes[index].previous, next = nodes[index].next;
            nodes[previous].next = next;
            if (next != none)
                nodes[next].previous = previous;
            nodes[index].previous = none;
            nodes[index].next = head;
            nodes[head].previous = index;
            bins.heads[from & binSlotMask] = index;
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

    void reset()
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
        foreach_reverse (uint i; 1 .. cast(uint) nodes_.length + 1)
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
        // A size has at most 31 bits, so `minimum`'s power of two is below 32.
        uint top = minimum / binsPerTop;
        uint leaves = bins.usedLeaf[top & 31] & (~0u << (minimum % binsPerTop));
        if (leaves == 0)
        {
            const tops = bins.usedTop & (~1u << (top & 31)); // the powers above
            if (tops == 0)
                return none;
            top = bsf(tops);
            leaves = bins.usedLeaf[top & 31];
        }
        bin = top * binsPerTop + bsf(leaves);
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
    // `from`, and writes `first` at the first of them (the caller counts the
    // allocation, if it is one).
    pragma(inline, true)
    void takeFront(ref Nodes nodes, ref Bins bins, ref Leaves leaves, uint index, uint from, uint size, uint first)
        @safe pure nothrow @nogc
    {
        const at = nodes[index].offset, had = nodes[index].size;
        debug assert(had >= size);
        if (had == size)
        {
            setEntry(leaves, at + size - 1, 0); // before `first`: they may be one granule
            setEntry(leaves, at, first);
            unlink(nodes, bins, index, from);
            releaseNode(nodes, index);
        }
        else
        {
            setEntry(leaves, at, first);
            nodes[index].offset = at + size;
            nodes[index].size = had - size;
            setEntry(leaves, at + size, index);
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
        setEntry(leaves, n.offset + head, live | size);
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

    // Frees `[g, g + s)`, coalescing with free neighbours; `right` is the
    // entry after it, 0 at the heap's end.
    pragma(inline, true)
    void release(ref Nodes nodes, ref Bins bins, ref Leaves leaves, uint g, uint s, uint right)
        @safe pure nothrow @nogc
    {
        const left = g > 0 ? entry(leaves, g - 1) : 0;
        if (isFree(left))
        {
            setEntry(leaves, g, 0); // inside the merged range, or its end, written below
            const had = nodes[left].size;
            uint size = had + s;
            if (had > 1)
                setEntry(leaves, g - 1, 0);
            if (isFree(right))
            {
                // Both: the left node takes the right one's range too.
                const rightSize = nodes[right].size;
                unlink(nodes, bins, right, binOf(rightSize));
                if (rightSize > 1)
                    setEntry(leaves, g + s, 0);
                size += rightSize;
                releaseNode(nodes, right);
            }
            nodes[left].size = size;
            setEntry(leaves, nodes[left].offset + size - 1, left);
            refileSized(nodes, bins, left, binOf(had), size);
        }
        else if (isFree(right))
        {
            const had = nodes[right].size;
            if (had > 1)
                setEntry(leaves, g + s, 0);
            nodes[right].offset = g;
            nodes[right].size = had + s;
            setEntry(leaves, g, right);
            refileSized(nodes, bins, right, binOf(had), had + s);
        }
        else
        {
            // A free range of its own: `link` sets the list fields.
            const index = acquireNode(nodes);
            nodes[index].offset = g;
            nodes[index].size = s;
            setEntry(leaves, g, index);
            setEntry(leaves, g + s - 1, index);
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
    assert(!heap.deallocate(a) && !heap.isLive(a));     // returned already: refused, in every build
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

@("tlsfHeap.limitOnGranulesAndAllocations")
@safe pure nothrow @nogc
unittest
{
    // By size alone, no heap built; the constructor asks the same.
    alias Heap = TlsfHeap!Slots;
    enum ulong limit = (1UL << 31) - 1;
    assert(!Heap.fits(limit - 1, 1) && Heap.fits(limit - 2, 1));
    assert(!Heap.fits(1, limit - 1) && Heap.fits(1, limit - 2));
    assert(!Heap.fits(1 << 30, (1 << 30) - 1) && Heap.fits(1 << 30, (1 << 30) - 2));
    assert(!Heap.fits(0, 1) && !Heap.fits(1, 0));
    // No sum that wraps.
    assert(!Heap.fits(ulong.max, 1) && !Heap.fits(1, ulong.max) && !Heap.fits(ulong.max, ulong.max));
    assert(!Heap.fits(1UL << 63, 1UL << 63) && !Heap.fits(1, uint.max) && !Heap.fits(1UL << 32, 1));
    // The same whatever the table.
    static assert(TlsfHeap!(Slots, Mallocator, 3, 12).fits(limit - 2, 1));
    static assert(!TlsfHeap!(Slots, Mallocator, 3, 12).fits(limit - 1, 1));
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
    // A paged heap makes its first and last leaves only:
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
