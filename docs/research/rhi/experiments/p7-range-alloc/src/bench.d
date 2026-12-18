/**
`p7-bench`: the range allocators against the C++ original's `HeapAllocator`,
Phobos's `BitmappedBlock` and `sparkles:vulkan`'s `DeviceMemory`, on the same
operation traces.

---
p7-bench --matrix               the capability matrix
p7-bench --write-traces DIR     the workloads, as traces both languages replay
p7-bench --replay DIR [--runs N] [--verify]
                                every allocator on every trace: ns per operation
                                (median of N runs), failures, fragmentation, and
                                how many of each allocator's placements differ
                                from the C++ RangeAllocator's (DIR/NAME.cpp.offsets,
                                from bench_cpp/build/bench). `--verify` checks
                                RAL16: exit 0 only when it holds on all four
                                traces, medians of 7 runs in both languages,
                                every counter read; 1 when a trace fails or
                                was not measured; 3 for a run filtered by
                                --traces or with other run counts (a
                                diagnostic, not RAL16's verdict).
---

The handles differ between the loops, and the net figures cannot remove
that: the C++ loop stores the allocator's 4-byte token (its empty loop a
constant 0), the D empty loop an 8-byte value that depends on the request,
and the D allocators' loops a 16-byte extent. Each language's empty loop
does its own stores; what differs between an empty loop and its allocator's
(a 4- against 16-byte handle) stays in the net figure. The gross figures,
loop included, are printed beside the net ones.

A trace is a header (`P7TRACE1`, the space's capacity, its granule, the
allocation cap, the id count, the operation count) and 16-byte operations:
an allocation (`id`, `size`) or a free (`id` with the top bit set). Frees
name ids the generator allocated; an allocator that failed that allocation
skips its free. Every replay writes the offset of each allocation (or
`ulong.max`) so that placements can be compared and fragmentation measured
the same way for all.
*/
module bench;

import core.time : MonoTime;

import std.algorithm : max, min, sort;
import std.experimental.allocator.building_blocks.bitmapped_block : BitmappedBlock;
import std.experimental.allocator.mallocator : Mallocator;
import std.experimental.allocator.mmap_allocator : MmapAllocator;
import std.file : exists, mkdirRecurse, read, write;
import std.format : format;
import std.path : buildPath;
import std.stdio : writefln, writeln;

import range_alloc;
import bench_counters : Counters, Counts;
import matrix : capabilityMatrix;

/// One operation of a trace.
struct Op
{
    uint idAndKind; // the top bit: free
    uint padding;
    ulong size;

    bool isFree() const => (idAndKind & 0x8000_0000) != 0;
    uint id() const => idAndKind & 0x7fff_ffff;
}

static assert(Op.sizeof == 16);

struct Header
{
    char[8] magic = "P7TRACE1";
    ulong capacity, granule;
    uint maxAllocations, ids;
    ulong ops;
}

static assert(Header.sizeof == 40);

struct Trace
{
    string name;
    Header header;
    Op[] ops;
    string what;
}

// ── the workloads ────────────────────────────────────────────────────────────

struct Rng
{
    ulong state;

    ulong next()
    {
        ulong z = (state += 0x9E3779B97F4A7C15UL);
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL;
        return z ^ (z >> 31);
    }

    ulong below(ulong n) => next() % n;
    bool chance(uint percent) => below(100) < percent;
}

/**
Steady state around `targetBytes` live: allocate while under the target (and
sometimes over it), free a random live id otherwise.
*/
Trace churn(string name, string what, ulong capacity, ulong granule, uint maxAllocations, ulong targetBytes,
    size_t count, ulong seed, scope ulong delegate(ref Rng) size)
{
    auto rng = Rng(seed);
    Trace t;
    t.name = name;
    t.what = what;
    t.header = Header(capacity: capacity, granule: granule, maxAllocations: maxAllocations);
    uint[] live;
    ulong[] sizes;
    ulong liveBytes;
    uint nextId;
    foreach (_; 0 .. count)
    {
        const grow = live.length == 0 || liveBytes < targetBytes ? rng.chance(90) : rng.chance(10);
        if (grow && live.length < maxAllocations)
        {
            const s = size(rng);
            t.ops ~= Op(nextId, 0, s);
            sizes ~= s;
            live ~= nextId++;
            liveBytes += s;
        }
        else if (live.length)
        {
            const i = cast(size_t) rng.below(live.length);
            t.ops ~= Op(live[i] | 0x8000_0000, 0, 0);
            liveBytes -= sizes[live[i]];
            live[i] = live[$ - 1];
            live = live[0 .. $ - 1];
        }
    }
    t.header.ids = nextId;
    t.header.ops = t.ops.length;
    return t;
}

Trace[] workloads()
{
    Trace[] all;
    // Textures in P2's 512 MiB texture heap at a 64 KiB placement granule:
    // square and 2:1 power-of-two RGBA8 textures, 16..2048 px, small ones most
    // common (glyph pages, icons), about 70 % of the heap live.
    all ~= churn("textures", "512 MiB heap, 64 KiB granule, 16-2048 px RGBA8 textures, ~70 % live",
        512UL << 20, 64 << 10, 4096, 358UL << 20, 200_000, 1, (ref Rng r) {
            const e = 4 + (r.chance(70) ? r.below(4) : r.below(8)); // 16 .. 2048
            const w = 1UL << e, h = r.chance(50) ? w : w / 2;
            return w * h * 4;
        });
    // Roots and instance batches in a 64 MiB CPU-visible heap at the C++
    // HeapAllocator's 16-byte granule: mostly 48-64 B roots, some 1-16 KiB
    // instance arrays, ~10 000 live.
    all ~= churn("roots", "64 MiB heap, 16 B granule, 48-64 B roots and 1-16 KiB instance arrays",
        64UL << 20, 16, 65_536, 8UL << 20, 1_000_000, 2, (ref Rng r) {
            return r.chance(90) ? 48 + 16 * r.below(2) : (1UL << (10 + r.below(5)));
        });
    // Descriptor slots: 65 536 slots, one at a time, ~30 000 live.
    all ~= churn("slots", "65 536 descriptor slots, one each, ~30 000 live",
        65_536, 1, 65_536, 30_000, 1_000_000, 3, (ref Rng r) => 1UL);
    // Fragmentation: sizes log-uniform from 256 B to 8 MiB in a 256 MiB heap
    // kept ~85 % full.
    all ~= churn("mixed", "256 MiB heap, 256 B granule, 256 B-8 MiB log-uniform, ~85 % live",
        256UL << 20, 256, 16_384, 218UL << 20, 300_000, 4, (ref Rng r) {
            const e = 8 + r.below(15);
            return (1UL << e) + r.below(1UL << e);
        });
    return all;
}

void writeTrace(string path, in Trace t)
{
    auto bytes = (cast(const(ubyte)[])(&t.header)[0 .. 1]) ~ cast(const(ubyte)[]) t.ops;
    write(path, bytes);
}

Trace readTrace(string path, string name)
{
    import std.exception : enforce;

    auto bytes = cast(ubyte[]) read(path);
    enforce(bytes.length >= Header.sizeof, path ~ ": not a trace");
    Trace t;
    t.name = name;
    t.header = *cast(Header*) bytes.ptr;
    enforce(t.header.magic == "P7TRACE1", path ~ ": not a trace");
    enforce(t.header.capacity && isPow2(t.header.granule) && t.header.maxAllocations,
        path ~ ": a header with no space, no granule or no allocations");
    enforce((bytes.length - Header.sizeof) % Op.sizeof == 0
        && (bytes.length - Header.sizeof) / Op.sizeof == t.header.ops,
        format("%s: %s bytes of operations, the header says %s operations", path,
            bytes.length - Header.sizeof, t.header.ops));
    t.ops = cast(Op[]) bytes[Header.sizeof .. $];
    // The replays index by id, and store each allocation's offset, through
    // unchecked pointers: every id lies below `ids`, and is allocated at most
    // once and freed at most once, after its allocation, so the allocations
    // fit the `ids` offsets.
    auto state = new ubyte[t.header.ids]; // 0 unborn, 1 live, 2 freed
    foreach (k, ref op; t.ops)
    {
        enforce(op.id < t.header.ids, format("%s: operation %s names id %s of %s", path, k, op.id, t.header.ids));
        enforce(state[op.id] == (op.isFree ? 1 : 0), format("%s: operation %s %s id %s, which is %s", path, k,
            op.isFree ? "frees" : "allocates", op.id, ["unborn", "live", "freed"][state[op.id]]));
        state[op.id] = op.isFree ? 2 : 1;
    }
    return t;
}

// ── replays ──────────────────────────────────────────────────────────────────

/// What a replay measured.
struct Result
{
    string allocator;
    double nsPerOp;
    double[4] perOp; // instructions, cycles, L1d misses, LLC misses (medians)
    ulong failures;
    size_t bookkeeping; // host bytes the books held at the end of a run (0: not reported)
    ulong[] offsets; // per allocation op, `ulong.max` when it failed
    bool instructionsOk = true; // every run's instruction count read
}

/**
Replays `t` `runs` times through `make()`'s allocator; `alloc(a, size)`
returns an offset (`ulong.max` on failure) and a handle, `free(a, handle)`
returns it.
*/
Result replay(H, A, alias make, alias alloc, alias free)(in Trace t, string label, size_t runs)
{
    Result r;
    r.allocator = label;
    double[] times;
    double[][4] counts;
    auto counters = Counters.open();
    scope (exit)
        counters.close();
    auto handles = new H[t.header.ids];
    auto ok = new bool[t.header.ids];
    foreach (run; 0 .. runs)
    {
        auto a = make();
        ok[] = false;
        auto offsets = new ulong[t.header.ids];
        size_t allocations;
        ulong failures;
        counters.start();
        const t0 = MonoTime.currTime;
        // Unchecked indexing, as the C++ replay's: the loop measures the
        // allocator, not the harness's bounds checks.
        auto okp = ok.ptr, hp = handles.ptr, op_ = t.ops.ptr, offp = offsets.ptr;
        foreach (k; 0 .. t.ops.length)
        {
            const op = op_[k];
            const id = op.id;
            if (op.isFree)
            {
                if (okp[id])
                    free(a, hp[id]);
            }
            else
            {
                ulong offset;
                const got = alloc(a, op.size, offset, hp[id]);
                okp[id] = got;
                offp[allocations++] = got ? offset : ulong.max;
                failures += !got;
            }
        }
        const t1 = MonoTime.currTime;
        const c = counters.stop();
        r.instructionsOk &= c.instructionsOk;
        times ~= double((t1 - t0).total!"nsecs") / t.ops.length;
        foreach (i, v; [c.instructions, c.cycles, c.l1dMisses, c.llcMisses])
            counts[i] ~= double(v) / t.ops.length;
        r.failures = failures;
        r.offsets = offsets[0 .. allocations];
        static if (__traits(hasMember, A, "bookkeepingBytes"))
            r.bookkeeping = a.bookkeepingBytes;
        destroyIfNeeded(a);
    }
    times.sort;
    r.nsPerOp = times[$ / 2];
    foreach (i; 0 .. 4)
    {
        counts[i].sort;
        r.perOp[i] = counts[i][$ / 2];
    }
    return r;
}

void destroyIfNeeded(A)(ref A a)
{
    static if (is(A == struct))
        destroy(a);
}

/**
External fragmentation, the same for every allocator, from its placements:
every 1 000 operations, `1 - largest free gap / free units`, averaged.
*/
double fragmentation(in Trace t, in ulong[] offsets)
{
    ulong[2][] live; // by id: [offset, end]
    live.length = t.header.ids;
    bool[] isLive = new bool[t.header.ids];
    size_t allocIndex;
    double sum = 0;
    size_t samples;
    const g = t.header.granule;
    foreach (k, ref op; t.ops)
    {
        if (op.isFree)
            isLive[op.id] = false;
        else
        {
            const o = offsets[allocIndex++];
            if (o != ulong.max)
            {
                live[op.id] = [o, o + (op.size + g - 1) / g * g];
                isLive[op.id] = true;
            }
        }
        if (k % 1000 == 999)
        {
            ulong[2][] sorted;
            foreach (id, l; isLive)
                if (l)
                    sorted ~= live[id];
            sorted.sort!((a, b) => a[0] < b[0]);
            ulong at, largest, free;
            foreach (s; sorted)
            {
                if (s[0] > at)
                {
                    largest = max(largest, s[0] - at);
                    free += s[0] - at;
                }
                at = max(at, s[1]);
            }
            const end = t.header.capacity / g * g;
            if (end > at)
            {
                largest = max(largest, end - at);
                free += end - at;
            }
            if (free)
            {
                sum += 1.0 - double(largest) / free;
                ++samples;
            }
        }
    }
    return samples ? sum / samples : 0;
}

ulong[] readOffsets(string path)
{
    import std.exception : enforce;

    if (!path.exists)
        return null;
    auto bytes = read(path);
    enforce(bytes.length % ulong.sizeof == 0, path ~ ": not whole offsets");
    return cast(ulong[]) bytes;
}

/// An extent and its tag.
struct Tagged
{
    Extent!Bytes extent;
    uint tag;
}

// The four D allocators and DeviceMemory, per trace.
Result[] replayAll(in Trace t, size_t runs, scope bool delegate(string) want)
{
    Result[] results;
    const cap = t.header.capacity, g = t.header.granule;
    const maxA = t.header.maxAllocations;

    if (want("harness"))
        results ~= replay!(ulong, ulong,
            () => 0UL,
            (ref ulong a, ulong n, out ulong o, out ulong h) { o = a; h = n; return true; },
            (ref ulong a, ref ulong h) {})(t, "harness (no allocator)", runs);

    if (want("OffsetHeap"))
    results ~= replay!(Extent!Bytes, OffsetHeap!Bytes,
        () => OffsetHeap!Bytes(0, cap, maxA, g),
        (ref OffsetHeap!Bytes a, ulong n, out ulong o, out Extent!Bytes h) {
            h = a.allocate(n);
            o = h.offset;
            return h.length != 0;
        },
        (ref OffsetHeap!Bytes a, ref Extent!Bytes h) { a.deallocate(h); })(t, "OffsetHeap", runs);

    // The tagged currency: OffsetHeap frees by the node index it hands out.
    if (want("OffsetHeap by tag"))
        results ~= replay!(Tagged, OffsetHeap!Bytes,
            () => OffsetHeap!Bytes(0, cap, maxA, g),
            (ref OffsetHeap!Bytes a, ulong n, out ulong o, out Tagged h) {
                h.extent = a.allocate(n, h.tag);
                o = h.extent.offset;
                return h.extent.length != 0;
            },
            (ref OffsetHeap!Bytes a, ref Tagged h) { a.deallocate(h.extent, h.tag); })(t, "OffsetHeap by tag", runs);

    // The default (dense, 3 sub-bin bits), paged, and the bins' precision.
    static foreach (variant; [[3, 0], [3, 12], [4, 0], [5, 0]])
    {{
        alias T = TlsfHeap!(Bytes, Mallocator, variant[0], variant[1]);
        enum label = variant == [3, 0] ? "TlsfHeap" : variant == [3, 12] ? "TlsfHeap paged"
            : format("TlsfHeap!%s", variant[0]);
        if (want(variant == [3, 0] ? "TlsfHeap" : variant == [3, 12] ? "TlsfHeap paged" : "TlsfHeap!n"))
            results ~= replay!(Extent!Bytes, T,
                () => T(0, cap, maxA, g),
                (ref T a, ulong n, out ulong o, out Extent!Bytes h) {
                    h = a.allocate(n);
                    o = h.offset;
                    return h.length != 0;
                },
                (ref T a, ref Extent!Bytes h) { a.deallocate(h); })(t, label, runs);
    }}

    static foreach (bs; [1UL, 16, 256, 64 << 10])
        if (g == bs)
        {
            if (want("BitmapBlocks"))
            results ~= replay!(Extent!Bytes, BitmapBlocks!bs,
        () => BitmapBlocks!bs(0, cap),
        (ref BitmapBlocks!bs a, ulong n, out ulong o, out Extent!Bytes h) {
                    h = a.allocate(n);
                    o = h.offset;
                    return h.length != 0;
                },
        (ref BitmapBlocks!bs a, ref Extent!Bytes h) { a.deallocate(h); })(t, "BitmapBlocks", runs);

            alias Phobos = BitmappedBlock!(bs, bs < 8 ? 1 : 8, MmapAllocator);
            // Phobos's bitmap sits in front of its blocks: give it room for
            // the same number of blocks, and measure offsets from its first.
            const bitmapBytes = (cap / bs + 63) / 64 * 8;
            const(void)* origin;
            if (want("Phobos"))
            results ~= replay!(void[], Phobos,
        () {
                    auto a = Phobos(cap + bitmapBytes + 2 * bs);
                    // Its first block (the payload's start): the offset origin.
                    auto first = a.allocate(1);
                    origin = first.ptr;
                    a.deallocate(first);
                    return a;
                },
        (ref Phobos a, ulong n, out ulong o, out void[] h) {
                    h = a.allocate(n);
                    o = h is null ? 0 : cast(ulong)(h.ptr - origin);
                    return h !is null;
                },
        (ref Phobos a, ref void[] h) { a.deallocate(h); })(t, "Phobos BitmappedBlock", runs);
        }

    version (DeviceMemoryBench)
        if ((g == 64 << 10 || g == 256) && want("DeviceMemory"))
            results ~= replayDeviceMemory(t, runs);
    return results;
}

// ── main ─────────────────────────────────────────────────────────────────────

int main(string[] args)
{
    import std.algorithm : canFind, splitter;
    import std.array : array;
    import std.getopt : getopt;

    bool showMatrix, characterise, noFragmentation, verify;
    string writeDir, replayDir, only, traces;
    size_t runs = 7;
    getopt(args, "matrix", &showMatrix, "write-traces", &writeDir, "replay", &replayDir, "runs", &runs,
        "only", &only, "traces", &traces, "characterise", &characterise, "no-fragmentation", &noFragmentation,
        "verify", &verify);
    if (runs < 1)
    {
        writefln("error: --runs must be at least 1");
        return 2;
    }
    double frag(in Trace t, in ulong[] offsets) => noFragmentation ? double.nan : fragmentation(t, offsets);
    const onlyNames = only.length ? only.splitter(',').array : null;
    const traceNames = traces.length ? traces.splitter(',').array : null;
    bool want(string label)
    {
        if (label == "harness")
            return true; // every net figure needs it
        if (onlyNames is null)
            return true;
        foreach (n; onlyNames)
            if (label == n)
                return true;
        return false;
    }

    if (showMatrix)
        writeln(capabilityMatrix());
    if (writeDir.length)
    {
        mkdirRecurse(writeDir);
        foreach (t; workloads())
        {
            writeTrace(buildPath(writeDir, t.name ~ ".trace"), t);
            ulong allocs;
            foreach (ref op; t.ops)
                allocs += !op.isFree;
            writefln("%-9s %8s ops (%7s allocations): %s", t.name, t.ops.length, allocs, t.what);
        }
    }
    if (characterise)
        foreach (t; workloads())
            if (traceNames is null || traceNames.canFind(t.name))
                writeln(characteriseTrace(t));
    bool ral16Holds = true, cppRunsAllSeven = true;
    size_t tracesChecked;
    if (verify && !replayDir.length)
    {
        writefln("RAL16: not verified: --verify needs --replay DIR");
        return 1;
    }
    if (replayDir.length)
    {
        foreach (w; workloads())
        {
            if (traceNames !is null && !traceNames.canFind(w.name))
                continue;
            auto t = readTrace(buildPath(replayDir, w.name ~ ".trace"), w.name);
            writefln("\n## %s: %s, %s ops", t.name, w.what, t.ops.length);
            writefln("%-28s %7s %8s %7s %9s %8s %7s %7s %9s %8s %10s", "allocator", "ns/op", "instr/op",
                "net ns", "net instr", "cyc/op", "L1d/op", "LLC/op", "failures", "frag", "books B/KiB");
            // Net figures: less the same language's replay loop over no allocator.
            auto results = replayAll(t, runs, &want);
            Result harness;
            foreach (r; results)
                if (r.allocator == "harness (no allocator)")
                    harness = r;
            double[7] readCounts(string path)
            {
                import std.conv : to;

                // Five medians, the run count, and whether every run's
                // instruction count was read; NaN where the file has none.
                double[7] v = double.nan;
                if (!path.exists)
                    return v;
                size_t k;
                foreach (f; (cast(string) read(path)).splitter(' '))
                    if (k < 7)
                        v[k++] = f.to!double;
                return v;
            }
            auto cpp = readOffsets(buildPath(replayDir, t.name ~ ".cpp.offsets"));
            const cppTime = buildPath(replayDir, t.name ~ ".cpp.time");
            ulong allocationOps;
            foreach (ref op; t.ops)
                allocationOps += !op.isFree;
            if (cpp !is null && cpp.length != allocationOps)
            {
                writefln("error: %s.cpp.offsets has %s placements, the trace %s allocations", t.name, cpp.length,
                    allocationOps);
                return 1;
            }
            double[7] v = double.nan, h = double.nan;
            ulong cppFailures;
            bool checked;
            if (cpp !is null && want("C++"))
            {
                alias failures = cppFailures;
                foreach (o; cpp)
                    failures += o == ulong.max;
                v = readCounts(cppTime);
                h = readCounts(buildPath(replayDir, t.name ~ ".cpp.harness"));
                writefln("%-28s %7.1f %8.1f %7s %9s %8.1f %7.2f %7.2f %9s %8s %10s", "C++ harness (no allocator)",
                    h[0], h[1], "-", "-", h[2], h[3], h[4], 0, "-", "-");
                // Its books: 2 maxAllocations + 1 nodes of 28 bytes and as many 4-byte free-list entries.
                const cppBooks = (2.0 * t.header.maxAllocations + 1) * 32;
                writefln("%-28s %7.1f %8.1f %7.1f %9.1f %8.1f %7.2f %7.2f %9s %7.1f%% %10.2f", "C++ RangeAllocator",
                    v[0], v[1], v[0] - h[0], v[1] - h[1], v[2], v[3], v[4], failures, 100 * frag(t, cpp),
                    cppBooks / (t.header.capacity / 1024.0));
            }
            foreach (r; results)
            {
                const isHarness = r.allocator == "harness (no allocator)";
                writefln("%-28s %7.1f %8.1f %7s %9s %8.1f %7.2f %7.2f %9s %7.1f%% %10s", r.allocator, r.nsPerOp,
                    r.perOp[0], isHarness ? "-" : format("%.1f", r.nsPerOp - harness.nsPerOp),
                    isHarness ? "-" : format("%.1f", r.perOp[0] - harness.perOp[0]), r.perOp[1], r.perOp[2],
                    r.perOp[3], r.failures, isHarness ? 0.0 : 100 * frag(t, r.offsets),
                    r.bookkeeping ? format("%.2f", r.bookkeeping / (t.header.capacity / 1024.0)) : "-");
                if (cpp !is null && !isHarness)
                {
                    // Every allocator's count, mismatches included: the C++
                    // bins' allocators must show 0, the others need not.
                    if (r.offsets.length != cpp.length)
                    {
                        writefln("error: %s placed %s allocations, the trace has %s", r.allocator,
                            r.offsets.length, cpp.length);
                        return 1;
                    }
                    size_t differ;
                    foreach (i, o; cpp)
                        differ += o != r.offsets[i];
                    writefln("    %s vs C++: %s of %s placements differ", r.allocator, differ, cpp.length);
                    if (r.allocator == "TlsfHeap")
                    {
                        ral16Holds &= checkRal16(t.name, r, harness, v[0 .. 5], h[0 .. 5], cppFailures, differ,
                            v[6] == 1 && h[6] == 1);
                        checked = true;
                        ++tracesChecked;
                        if (v[5] != 7 || h[5] != 7)
                            cppRunsAllSeven = false;
                    }
                }
            }
            if (verify && !checked)
            {
                writefln("RAL16 %s: FAIL, not measured (C++ results in %s, and TlsfHeap, are needed)", t.name,
                    replayDir);
                ral16Holds = false;
            }
        }
    }
    if (verify)
    {
        // The verdict is RAL16's only for all four traces, medians of 7
        // replays in both languages; anything less is a diagnostic run, with
        // a verdict (and an exit status) of its own.
        const full = tracesChecked == workloads().length && runs == 7 && cppRunsAllSeven;
        if (!ral16Holds)
            writefln("\nRAL16: FAILS");
        else if (full)
            writefln("\nRAL16: holds on every trace");
        else
            writefln("\nRAL16: not verified (a diagnostic run: %s of %s traces, %s D runs, C++ runs %s); "
                ~ "the traces measured pass", tracesChecked, workloads().length, runs,
                cppRunsAllSeven ? "7" : "not 7");
        return !ral16Holds ? 1 : full ? 0 : 3;
    }
    return 0;
}

/**
RAL16 on one trace: the default `TlsfHeap`'s net instructions at most 0.95
times the C++ allocator's, its net time at most 1.0 times, no more
failures, and (RAL15) every placement the C++ allocator's. Prints the
verdict; `false` when it fails.
*/
bool checkRal16(string trace, in Result tlsf, in Result dHarness, in double[5] cpp, in double[5] cppHarness,
    ulong cppFailures, size_t differ, bool cppInstructionsOk)
{
    // Every run's instruction count, in both languages and both loops: a
    // median over runs that include failed reads (zeros) can look valid.
    if (!tlsf.instructionsOk || !dHarness.instructionsOk || !cppInstructionsOk)
    {
        writefln("RAL16 %s: FAIL, an instruction counter failed in a run (D TlsfHeap %s, D empty %s, C++ %s)",
            trace, tlsf.instructionsOk, dHarness.instructionsOk, cppInstructionsOk);
        return false;
    }
    import std.math : isNaN;

    const dNs = tlsf.nsPerOp - dHarness.nsPerOp, dInstr = tlsf.perOp[0] - dHarness.perOp[0];
    const cNs = cpp[0] - cppHarness[0], cInstr = cpp[1] - cppHarness[1];
    if (isNaN(cNs) || isNaN(cInstr))
    {
        writefln("RAL16 %s: FAIL, no C++ figures", trace);
        return false;
    }
    // Every figure measured, and every baseline positive: a counter that
    // failed to open reads 0, and a ratio over a zero or negative net figure
    // means nothing.
    import std.math : isFinite;

    static bool positive(double x) => isFinite(x) && x > 0;
    if (!positive(tlsf.perOp[0]) || !positive(dHarness.perOp[0]) || !positive(cpp[1]) || !positive(cppHarness[1])
        || !positive(tlsf.nsPerOp) || !positive(dHarness.nsPerOp) || !positive(cpp[0]) || !positive(cppHarness[0])
        || !positive(dInstr) || !positive(cInstr) || !positive(dNs) || !positive(cNs))
    {
        writefln("RAL16 %s: FAIL, invalid measurements (instructions D %s, D empty %s, C++ %s, C++ empty %s; "
            ~ "ns D %s, D empty %s, C++ %s, C++ empty %s)", trace, tlsf.perOp[0], dHarness.perOp[0], cpp[1],
            cppHarness[1], tlsf.nsPerOp, dHarness.nsPerOp, cpp[0], cppHarness[0]);
        return false;
    }
    const instr = dInstr / cInstr, time = dNs / cNs;
    const ok = instr <= 0.95 && time <= 1.0 && tlsf.failures <= cppFailures && differ == 0;
    writefln("RAL16 %s: %s; net instructions %.1f vs %.1f (%.3fx, <= 0.95), net time %.2f vs %.2f ns (%.3fx, <= 1.0), "
        ~ "failures %s vs %s, %s placements differ", trace, ok ? "PASS" : "FAIL", dInstr, cInstr, instr, dNs, cNs,
        time, tlsf.failures, cppFailures, differ);
    return ok;
}

/**
What a trace asks for: the request sizes (in granules), how long an
allocation lives (in operations, to its free or the trace's end), and the
peak of live allocations and live units.
*/
string characteriseTrace(in Trace t)
{
    const g = t.header.granule;
    ulong[] sizes, lifetimes;
    auto bornAt = new size_t[t.header.ids];
    auto sizeOf = new ulong[t.header.ids];
    auto freed = new bool[t.header.ids];
    ulong live, liveUnits, peakLive, peakUnits;
    foreach (k, ref op; t.ops)
    {
        if (op.isFree)
        {
            lifetimes ~= k - bornAt[op.id];
            freed[op.id] = true;
            --live;
            liveUnits -= sizeOf[op.id];
        }
        else
        {
            const s = (op.size + g - 1) / g;
            sizes ~= s;
            bornAt[op.id] = k;
            sizeOf[op.id] = s * g;
            ++live;
            liveUnits += s * g;
            peakLive = max(peakLive, live);
            peakUnits = max(peakUnits, liveUnits);
        }
    }
    ulong stillLive;
    foreach (id; 0 .. t.header.ids)
        if (!freed[id])
        {
            lifetimes ~= t.ops.length - bornAt[id];
            ++stillLive;
        }
    sizes.sort;
    lifetimes.sort;
    ulong q(ulong[] a, double f) => a.length ? a[min(a.length - 1, cast(size_t)(f * a.length))] : 0;
    ulong distinct = sizes.length ? 1 : 0;
    foreach (i; 1 .. sizes.length)
        distinct += sizes[i] != sizes[i - 1];
    ulong small; // requests of at most 4 granules
    foreach (s; sizes)
        small += s <= 4;
    return format("%-9s granule %s, %s granules; %s allocations, %s distinct sizes, %.1f%% of at most 4 granules\n"
        ~ "          size (granules) p0 %s p10 %s p50 %s p90 %s p99 %s p100 %s\n"
        ~ "          lifetime (ops)  p10 %s p50 %s p90 %s p99 %s; %s never freed\n"
        ~ "          peak live %s allocations, %s units (%.1f%% of the space); alignment: none asked",
        t.name, g, t.header.capacity / g, sizes.length, distinct, 100.0 * small / sizes.length,
        q(sizes, 0), q(sizes, 0.1), q(sizes, 0.5), q(sizes, 0.9), q(sizes, 0.99), sizes.length ? sizes[$ - 1] : 0,
        q(lifetimes, 0.1), q(lifetimes, 0.5), q(lifetimes, 0.9), q(lifetimes, 0.99), stillLive,
        peakLive, peakUnits, 100.0 * peakUnits / t.header.capacity);
}

// ── DeviceMemory, over a fake backend ────────────────────────────────────────

version (DeviceMemoryBench):


import sparkles.vulkan.memory : DeviceMemory, DeviceRegion, MemoryConfig, MemoryRequest, Tiling;
import sparkles.vulkan.vulkan_c;

/// One device-local memory type; the first device allocation succeeds and the
/// rest fail, so the allocator has exactly one heap of the trace's capacity.
struct FakeBackend
{
    VkPhysicalDeviceMemoryProperties properties;
    uint allocations;

    static FakeBackend make()
    {
        FakeBackend b;
        b.properties.memoryTypeCount = 1;
        b.properties.memoryTypes[0].propertyFlags = VkMemoryPropertyFlagBits.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        return b;
    }

    ref const(VkPhysicalDeviceMemoryProperties) memoryProperties() const return => properties;
    ulong nonCoherentAtomSize() const => 64;
    uint maxAllocationCount() const => 4096;

    VkResult allocate(uint typeIndex, ulong size, out VkDeviceMemory memory) @trusted
    {
        if (allocations++)
            return VkResult.VK_ERROR_OUT_OF_DEVICE_MEMORY;
        memory = cast(VkDeviceMemory) cast(void*) 0x1000;
        return VkResult.VK_SUCCESS;
    }

    void free(VkDeviceMemory memory)
    {
        --allocations;
    }

    VkResult map(VkDeviceMemory, out void* host) => VkResult.VK_ERROR_MEMORY_MAP_FAILED;
    void unmap(VkDeviceMemory) {}
    VkResult flush(VkDeviceMemory, ulong, ulong) => VkResult.VK_SUCCESS;
}

Result replayDeviceMemory(in Trace t, size_t runs)
{
    // DeviceMemory's block size is its placement granule; 64 KiB is its default.
    const block = max(t.header.granule, 64UL << 10);
    const config = MemoryConfig(blockSize: block, allocationSize: t.header.capacity / block * block);
    alias D = DeviceMemory!FakeBackend;
    return replay!(DeviceRegion, D*,
        () => new D(FakeBackend.make(), config),
        (ref D* a, ulong n, out ulong o, out DeviceRegion h) {
            auto r = a.allocate(MemoryRequest(size: n, required: VkMemoryPropertyFlagBits
                .VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, tiling: Tiling.optimal));
            if (r.hasError)
                return false;
            h = r.value;
            o = h.offset;
            return true;
        },
        (ref D* a, ref DeviceRegion h) { a.deallocate(h); })(t, format("DeviceMemory (%s KiB blocks)", block >> 10), runs);
}
