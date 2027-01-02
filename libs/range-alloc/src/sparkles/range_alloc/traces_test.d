/**
The four recorded traces, and the C++ allocator's placements on them.

A trace is a seeded workload of allocations and frees. Two digests pin it down:
one of its operations, so that what is replayed is what was recorded, and one
of every offset the C++ original's `RangeAllocator` (No Graphics API at
`ffd9f2ab`) gave, failures included. Both heaps must give the same. The
benchmark in `libs/range-alloc/bench` replays the same traces through the C++
allocator itself, and prints these digests.
*/
module sparkles.range_alloc.traces_test;

import std.experimental.allocator.mallocator : Mallocator;
import std.format : format;

import sparkles.range_alloc;
import sparkles.range_alloc.model_test : Rng;

/// One operation: an allocation of `size` units named `id`, or its free.
struct Op
{
    private uint idAndKind; // the top bit: free
    private uint padding;
    ulong size;

    bool isFree() const @safe pure nothrow @nogc => (idAndKind & 0x8000_0000) != 0;
    uint id() const @safe pure nothrow @nogc => idAndKind & 0x7fff_ffff;
}

static assert(Op.sizeof == 16); // the C++ side reads the same bytes

/// A workload over `[0, capacity)`.
struct Trace
{
    string name, what;
    ulong capacity, granule;
    uint maxAllocations;
    ulong recordedOps;        /// the digest of `ops` when it was recorded
    ulong recordedPlacements; /// the C++ allocator's (`Digest` of each offset)
    uint recordedFailures;    /// ditto: the requests it refused

    Op[] ops;
    uint ids; /// one more than the largest id
}

/// FNV-1a, 64 bits, over the bytes of `ulong`s, lowest first.
struct Digest
{
    ulong value = 0xCBF2_9CE4_8422_2325;

    void put(ulong word) @safe pure nothrow @nogc
    {
        foreach (i; 0 .. 8)
        {
            value ^= (word >> (8 * i)) & 0xFF;
            value *= 0x100_0000_01B3;
        }
    }

    static ulong of(in Op[] ops) @safe pure nothrow @nogc
    {
        Digest d;
        foreach (ref op; ops)
        {
            d.put(op.idAndKind);
            d.put(op.size);
        }
        return d.value;
    }

    static ulong of(in ulong[] offsets) @safe pure nothrow @nogc
    {
        Digest d;
        foreach (o; offsets)
            d.put(o);
        return d.value;
    }
}

/// The names of the four traces.
static immutable string[4] traceNames = ["textures", "roots", "slots", "mixed"];

/// The trace of that name, its operations made afresh and checked against the
/// digest they were recorded with.
Trace recorded(string name) @safe
{
    Trace t;
    switch (name)
    {
    case "textures":
        // A 512 MiB texture heap at a 64 KiB placement granule: square and 2:1
        // power-of-two textures, small ones most common, most of them live.
        t = Trace(name, "512 MiB heap, 64 KiB granule, 16-2048 px RGBA8 textures, ~70 % live",
            512UL << 20, 64 << 10, 4096, 0x74d42c811d838536, 0xb734b3eb077c00eb, 9);
        churn(t, 358UL << 20, 200_000, 1, (ref Rng r) {
            const e = 4 + (r.chance(70) ? r.below(4) : r.below(8)); // 16 .. 2048
            const w = 1UL << e, h = r.chance(50) ? w : w / 2;
            return w * h * 4;
        });
        break;
    case "roots":
        t = Trace(name, "64 MiB heap, 16 B granule, 48-64 B roots and 1-16 KiB instance arrays",
            64UL << 20, 16, 65_536, 0xc1d48953e3a01046, 0x1ad14e9b020c29b6, 0);
        churn(t, 8UL << 20, 1_000_000, 2, (ref Rng r) {
            return r.chance(90) ? 48 + 16 * r.below(2) : (1UL << (10 + r.below(5)));
        });
        break;
    case "slots":
        t = Trace(name, "65 536 descriptor slots, one each, ~30 000 live", 65_536, 1, 65_536, 0x19e00b996c207b1e, 0xe2ef2038977de33e, 0);
        churn(t, 30_000, 1_000_000, 3, (ref Rng r) => 1UL);
        break;
    case "mixed":
        // Fragmentation: sizes log-uniform, the heap kept almost full.
        t = Trace(name, "256 MiB heap, 256 B granule, 256 B-8 MiB log-uniform, ~85 % live",
            256UL << 20, 256, 16_384, 0x8f892b2514bfee89, 0xa045f9be8047887a, 2058);
        churn(t, 218UL << 20, 300_000, 4, (ref Rng r) {
            const e = 8 + r.below(15);
            return (1UL << e) + r.below(1UL << e);
        });
        break;
    default:
        assert(0, "no trace `" ~ name ~ "`");
    }
    if (Digest.of(t.ops) != t.recordedOps)
        throw new Exception(format("%s: not the trace that was recorded (digest %#018x)", name, Digest.of(t.ops)));
    return t;
}

// Steady state around `targetUnits` live: allocate while under the target (and
// sometimes over it), free a random live id otherwise.
private void churn(ref Trace t, ulong targetUnits, size_t count, ulong seed,
    scope ulong delegate(ref Rng) @safe size) @safe
{
    auto rng = Rng(seed);
    uint[] live;
    ulong[] sizes;
    ulong liveUnits;
    t.ops.reserve(count);
    foreach (_; 0 .. count)
    {
        const grow = live.length == 0 || liveUnits < targetUnits ? rng.chance(90) : rng.chance(10);
        if (grow && live.length < t.maxAllocations)
        {
            const s = size(rng);
            t.ops ~= Op(t.ids, 0, s);
            sizes ~= s;
            live ~= t.ids++;
            liveUnits += s;
        }
        else if (live.length)
        {
            const i = cast(size_t) rng.below(live.length);
            t.ops ~= Op(live[i] | 0x8000_0000, 0, 0);
            liveUnits -= sizes[live[i]];
            live[i] = live[$ - 1];
            live = live[0 .. $ - 1];
            (() @trusted => cast(void) live.assumeSafeAppend)(); // the only slice of it
        }
    }
}

/// Why `t` cannot be replayed through unchecked arrays, or `null`: every id
/// must be below `ids`, allocated once, and freed at most once, after that.
string unfit(in Trace t) @safe pure
{
    auto state = new ubyte[t.ids]; // 0 unborn, 1 live, 2 freed
    foreach (k, ref op; t.ops)
    {
        if (op.id >= t.ids)
            return format("operation %s names id %s of %s", k, op.id, t.ids);
        if (state[op.id] != (op.isFree ? 1 : 0))
            return format("operation %s %s id %s, which is %s", k, op.isFree ? "frees" : "allocates", op.id,
                ["unborn", "live", "freed"][state[op.id]]);
        state[op.id] = op.isFree ? 2 : 1;
    }
    return null;
}

// Every allocation's offset, `ulong.max` where it failed.
private ulong[] placements(A)(ref A a, in Trace t) @safe
{
    auto live = new Extent!Bytes[t.ids];
    ulong[] offsets;
    offsets.reserve(t.ids);
    foreach (ref op; t.ops)
        if (op.isFree)
        {
            if (live[op.id])
                assert(a.deallocate(live[op.id]));
        }
        else
        {
            live[op.id] = a.allocate(op.size);
            offsets ~= live[op.id] ? live[op.id].offset : ulong.max;
        }
    return offsets;
}

private void checkPlacements(string name)() @safe
{
    import std.algorithm : count;

    const t = recorded(name);
    void check(A)(A a)
    {
        const got = placements(a, t);
        assert(got.count(ulong.max) == t.recordedFailures, A.stringof ~ ": other failures than the C++ allocator's");
        assert(Digest.of(got) == t.recordedPlacements,
            format("%s on %s: not the C++ allocator's placements (digest %#018x)", A.stringof, name, Digest.of(got)));
    }

    check(TlsfHeap!Bytes(0, t.capacity, t.maxAllocations, t.granule));
    check(TlsfHeap!(Bytes, Mallocator, 3, 12)(0, t.capacity, t.maxAllocations, t.granule));
    check(OffsetHeap!Bytes(0, t.capacity, t.maxAllocations, t.granule));
}

static foreach (name; traceNames)
    @("traces.placementsAreTheCppAllocators." ~ name)
    @safe
    unittest
    {
        checkPlacements!name();
    }

@("traces.unfit")
@safe
unittest
{
    Trace t;
    t.ids = 2;
    t.ops = [Op(0, 0, 8), Op(1, 0, 8), Op(0x8000_0000, 0, 0)];
    assert(unfit(t) is null);
    foreach (bad; [Op(2, 0, 8), Op(1, 0, 8), Op(0x8000_0000, 0, 0), Op(0x8000_0002, 0, 0)])
    {
        auto u = t;
        u.ops = t.ops ~ bad;
        assert(unfit(u) !is null);
    }
    t.ops = [Op(0x8000_0001, 0, 0)];
    assert(unfit(t) !is null); // freed before its allocation
}
