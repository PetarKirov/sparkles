/**
The widths a face has measured, by text: an open-addressing table over one
key arena, with each run's per-cluster advances in two parallel arrays.

Widths are in design units, so one entry serves every pixel size. Nothing
here allocates through the collector; growth doubles the slot table at
three-quarters load.
*/
module sparkles.text_layout.run_cache;

import core.lifetime : move;

import sparkles.base.buffer : HeapBuffer, Storage;

/// A move-only heap vector: the storage every text-layout table uses.
alias Vec(T) = HeapBuffer!(T, Storage.unique);

/// A measured run as the cache holds it.
struct CachedRun
{
    /// The run's advance in design units.
    double advance = 0;
    /// Per grapheme cluster (empty for one cluster): its end as a byte offset
    /// into the run, and the advance from the run's start to that end.
    /// Valid until the next `insert` into the same cache.
    const(uint)[] clusterEnds;
    /// ditto
    const(float)[] clusterAdvances;
    /// Per grapheme cluster: its `ClusterFlag` bits.
    const(ubyte)[] clusterFlags;
    /// How it was measured (the cache holds only `shaped` runs).
    RunOutcome outcome;
}

/// How a run was measured.
enum RunOutcome : ubyte
{
    /// Shaped, every cluster.
    shaped,
    /// Shaped, but for a grapheme cluster that shapes to more glyphs than
    /// any shaping call takes (`maxClusterGlyphs`): it counts half an em, as
    /// a painter draws it unshaped. A degradation, reported, not a failure.
    unshapedCluster,
    /// The shaping engine failed (the face's `shapingError` says why): the
    /// advance means nothing.
    failed,
}

/// What measuring a run learned about each of its clusters.
enum ClusterFlag : ubyte
{
    /// Shaping joins the cluster to the next one (a kerned pair, a
    /// ligature, a cursive join), so the run broken there and shaped as two
    /// would not measure the same.
    joinsNext = 1,
    /// A shaping call ends after the cluster: the run was measured shaped
    /// apart there (at a call's cap, or between the halves of a call whose
    /// glyphs overflowed it), so a painter shaping across it would draw
    /// other advances than were measured.
    callEnd = 2,
}

/// FNV-1a over `text`, never 0 (0 marks an empty slot).
ulong runHash(scope const(char)[] text) @safe pure nothrow @nogc
{
    ulong h = 0xcbf29ce484222325;
    foreach (c; text)
        h = (h ^ c) * 0x100000001b3;
    return h ? h : 1;
}

/// The cache: text → (advance, cluster table).
struct RunCache
{
    private static struct Slot
    {
        ulong hash;
        // Offsets into the arenas, which pass 4 GiB in a long-lived cache;
        // a run's own length and cluster count fit 32 bits.
        size_t keyStart, first;
        uint keyLength, count;
        double advance;
    }

    private Vec!Slot slots_;
    private size_t used_;
    private Vec!char keys_;
    private Vec!uint ends_;
    private Vec!float advances_;
    private Vec!ubyte flags_;

    @safe pure nothrow @nogc:

    @disable this(this);

    /// Runs held.
    size_t length() const => used_;

    /// The run cached for `text`, if any.
    bool find(scope const(char)[] text, ulong hash, out CachedRun run) const
    {
        if (!slots_.length)
            return false;
        const mask = slots_.length - 1;
        for (size_t i = hash & mask;; i = (i + 1) & mask)
        {
            const s = &slots_[i];
            if (s.hash == 0)
                return false;
            if (s.hash == hash && s.keyLength == text.length
                && keys_[s.keyStart .. s.keyStart + s.keyLength] == text)
            {
                run = CachedRun(s.advance, ends_[s.first .. s.first + s.count],
                    advances_[s.first .. s.first + s.count], flags_[s.first .. s.first + s.count]);
                return true;
            }
        }
    }

    /**
    Caches `text`'s advance and cluster table (the cluster arrays of equal
    length; empty for one cluster) and returns the cached view.
    */
    CachedRun insert(scope const(char)[] text, ulong hash, double advance,
        scope const(uint)[] clusterEnds, scope const(float)[] clusterAdvances, scope const(ubyte)[] clusterFlags)
    in (clusterEnds.length == clusterAdvances.length && clusterFlags.length == clusterEnds.length)
    in (text.length <= uint.max && clusterEnds.length <= uint.max)
    {
        if ((used_ + 1) * 4 > slots_.length * 3)
            grow();
        const first = ends_.length;
        ends_ ~= clusterEnds;
        advances_ ~= clusterAdvances;
        flags_ ~= clusterFlags;
        const keyStart = keys_.length;
        keys_ ~= text;
        const mask = slots_.length - 1;
        size_t i = hash & mask;
        while (slots_[i].hash != 0)
            i = (i + 1) & mask;
        slots_[i] = Slot(hash, keyStart, first, cast(uint) text.length, cast(uint) clusterEnds.length, advance);
        ++used_;
        return CachedRun(advance, ends_[first .. first + clusterEnds.length],
            advances_[first .. first + clusterEnds.length], flags_[first .. first + clusterEnds.length]);
    }

    /// Forgets everything, keeping the storage.
    void clear()
    {
        slots_.clear(releaseStorage: false);
        keys_.clear(releaseStorage: false);
        ends_.clear(releaseStorage: false);
        advances_.clear(releaseStorage: false);
        flags_.clear(releaseStorage: false);
        used_ = 0;
    }

    /// Bytes held by the table and its arenas.
    size_t bytes() const
        => slots_.capacity * Slot.sizeof + keys_.capacity + ends_.capacity * 4 + advances_.capacity * 4
            + flags_.capacity;

    private void grow()
    {
        const capacity = slots_.length ? slots_.length * 2 : 64;
        Vec!Slot next;
        next.length = capacity;
        next[][] = Slot.init;
        const mask = capacity - 1;
        foreach (ref s; slots_[])
        {
            if (s.hash == 0)
                continue;
            size_t i = s.hash & mask;
            while (next[i].hash != 0)
                i = (i + 1) & mask;
            next[i] = s;
        }
        slots_ = move(next);
    }
}

///
@("text_layout.runCache.insertFind")
@safe pure nothrow @nogc unittest
{
    RunCache c;
    uint[2] ends = [1, 2];
    float[2] adv = [10, 20];
    ubyte[2] flags = [1, 0];
    c.insert("ab", runHash("ab"), 20, ends[], adv[], flags[]);
    CachedRun r;
    assert(c.find("ab", runHash("ab"), r) && r.advance == 20 && r.clusterAdvances == [10f, 20f]
        && r.clusterFlags == [ubyte(1), 0]);
    assert(!c.find("abc", runHash("abc"), r));
    // Growth keeps every entry.
    char[4] k;
    foreach (i; 0 .. 500)
    {
        k[0] = cast(char) ('a' + i % 26);
        k[1] = cast(char) ('a' + i / 26 % 26);
        k[2] = cast(char) ('0' + i / 676);
        c.insert(k[0 .. 3], runHash(k[0 .. 3]), i, null, null, null);
    }
    assert(c.length == 501);
    k[0 .. 3] = "hc0"; // i = 7 + 26 * 2 = 59
    assert(c.find(k[0 .. 3], runHash(k[0 .. 3]), r) && r.advance == 59);
}

// A long-lived cache's key and cluster arenas pass 4 GiB (65,536 distinct
// 65,537-byte runs, each one grapheme): a slot's offset there, plus its
// run's length, must not wrap below where the run starts.
@("text_layout.runCache.offsetsPast4GiB")
@safe pure nothrow @nogc unittest
{
    static if (size_t.sizeof >= 8)
    {
        RunCache.Slot s;
        s.keyStart = uint.max;
        s.keyLength = 65_537;
        s.first = uint.max;
        s.count = 2;
        assert(s.keyStart + s.keyLength > uint.max, "the key's end wraps");
        assert(s.first + s.count > uint.max, "the cluster table's end wraps");
    }
}

// Nothing in this module trusts a whole function or template.
@("text_layout.runCache.trustBoundary")
@safe pure nothrow @nogc unittest
{
    // Every function, and every template instantiated as growth uses it.
    static void check(alias fn, string name)()
    {
        static foreach (a; __traits(getFunctionAttributes, fn))
            static assert(a != "@trusted" && a != "@system", name ~ " is " ~ a);
    }
    alias mod = __traits(parent, RunCache);
    static foreach (name; __traits(allMembers, mod))
        static if (__traits(compiles, { alias m = __traits(getMember, mod, name); }))
        {{
            alias m = __traits(getMember, mod, name);
            static if (__traits(compiles, __traits(getFunctionAttributes, m!(Vec!RunCache))))
                check!(m!(Vec!RunCache), name);
            else static if (is(typeof(&m) == function) || is(typeof(m) == function))
                check!(m, name);
        }}
    // Written members (the generated destructor and assignment are the
    // buffers' own).
    static foreach (name; __traits(allMembers, RunCache))
        static if (name[0 .. 2] != "__" && name != "opAssign"
            && __traits(compiles, __traits(getFunctionAttributes, __traits(getMember, RunCache, name))))
            check!(__traits(getMember, RunCache, name), name);
}
