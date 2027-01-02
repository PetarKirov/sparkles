/**
Which units were retired, at which point, and which are still out.

A retiring allocator (RAL10) answers two questions about ranges of units:
whether any unit of an extent is $(I outstanding), retired and not returned to
the parent, and the last point any unit of one was retired at. This keeps both
in a set of disjoint segments, a balanced tree (a treap) by offset, in nodes
from the allocator's own host memory.

A segment that is no longer outstanding keeps its point for the next user. Two
such neighbours become one at the later of their points: both points were
reached, and RAL10 lets a point held be replaced by any later one that was.
So the segments number at most two for each outstanding extent plus two for
each gap no extent was ever retired in, however long the allocator runs. The
rest of a last granule is such a gap where the parent cannot say how much an
extent occupies, or says less than it does (a list of spaces with unequal
granules): a coarse space then holds a segment a granule at most, not one.
*/
module sparkles.range_alloc.point_map;

import core.lifetime : move;

import sparkles.range_alloc.host;

/// The segments, in nodes from a host allocator the caller passes: the one
/// that holds the map returns the nodes with `dispose`.
package struct PointMap
{
    private static struct Node
    {
        ulong from, to, point;
        uint left, right; // the lower and the higher segments; 0 for none
        uint priority;
        bool outstanding;
    }

    // `@system`, as every book: made from the owner's host, returned to it.
    private @system HostArray!Node nodes__; // node `i` at `i - 1`
    private uint root_, spare_, spares_;
    private uint random_ = 0x9E37_79B9;

    @disable this(this);

    /// Room for one more `retire`; `false`, and nothing changed, when the
    /// host refuses it.
    bool reserve(H)(ref H host)
    {
        if (spares_ >= mostNodes)
            return true;
        const size_t had = nodes_.length, want = had ? 2 * had : 32;
        if (want > uint.max)
            return false;
        auto bigger = hostMakeArray!Node(host, want);
        if (bigger.length != want)
            return false;
        foreach (i; 0 .. had)
            bigger[i] = nodes_[i];
        disposeBooks(host, nodes_);
        nodes_ = move(bigger);
        foreach_reverse (i; had .. want)
            free(cast(uint) i + 1);
        return true;
    }

    /// Returns the nodes to the host they came from.
    void dispose(H)(ref H host)
    {
        disposeBooks(host, nodes_);
        root_ = spare_ = spares_ = 0;
    }

@safe pure nothrow @nogc:

    /// `[from, to)`, none of it outstanding, is retired at `point`. After a
    /// `reserve`.
    void retire(ulong from, ulong to, ulong point, bool outstanding = true)
    in (from < to)
    {
        uint below, within, above;
        split(root_, from, below, within);
        split(within, to, within, above);
        // A segment that starts before `from` may reach past it, or past `to`.
        if (const last = highest(below))
        {
            const end = at(last).to;
            if (end > from)
            {
                at(last).to = from;
                if (end > to)
                    above = merge(make(to, end, at(last).point, at(last).outstanding), above);
            }
        }
        if (const last = highest(within))
            if (at(last).to > to)
                above = merge(make(to, at(last).to, at(last).point, at(last).outstanding), above);
        freeAll(within);
        root_ = merge(merge(below, make(from, to, point, outstanding)), above);
        if (!outstanding)
            settle(from);
    }

    /// The segment retired at `from` is outstanding no longer. Allocates
    /// nothing.
    void settle(ulong from)
    {
        uint below, here, above;
        split(root_, from, below, here);
        split(here, from + 1, here, above);
        assert(here, "no extent was retired here");
        at(here).outstanding = false;
        // Its settled neighbours join it.
        if (const last = highest(below))
            if (!at(last).outstanding && at(last).to == from)
            {
                uint rest, joined;
                split(below, at(last).from, rest, joined);
                at(here).from = at(joined).from;
                at(here).point = max(at(here).point, at(joined).point);
                free(joined);
                below = rest;
            }
        if (const next = lowest(above))
            if (!at(next).outstanding && at(next).from == at(here).to)
            {
                uint rest, joined;
                split(above, at(next).from + 1, joined, rest);
                at(here).to = at(joined).to;
                at(here).point = max(at(here).point, at(joined).point);
                free(joined);
                above = rest;
            }
        root_ = merge(merge(below, here), above);
    }

    /// Whether a unit of `[from, to)` is outstanding.
    bool anyOutstanding(ulong from, ulong to) const
    {
        bool any;
        each(root_, from, to, (in Node n) { any |= n.outstanding; });
        return any;
    }

    /// The latest point a unit of `[from, to)` was retired at; 0 for none.
    ulong lastPoint(ulong from, ulong to) const
    {
        ulong last;
        each(root_, from, to, (in Node n) { last = max(last, n.point); });
        return last;
    }

    /// Forgets every segment.
    void clear()
    {
        freeAll(root_);
        root_ = 0;
    }

    /// The segments held.
    size_t length() const => nodes_.length - spares_;

private:
    // `retire` makes the new segment and at most one more: what was one
    // segment around it is two.
    enum uint mostNodes = 2;

    ref inout(HostArray!Node) nodes_() inout return @trusted => nodes__;

    // `@trusted`: the nodes move only in `reserve`, which holds no reference.
    ref inout(Node) at(uint i) inout return @trusted => nodes_.at(i - 1);

    static ulong max(ulong a, ulong b) => a > b ? a : b;

    uint make(ulong from, ulong to, ulong point, bool outstanding)
    {
        const i = spare_;
        assert(i, "no node reserved");
        spare_ = at(i).left;
        --spares_;
        // xorshift32: the shape of the tree must not follow the offsets'.
        random_ ^= random_ << 13;
        random_ ^= random_ >> 17;
        random_ ^= random_ << 5;
        at(i) = Node(from, to, point, 0, 0, random_, outstanding);
        return i;
    }

    void free(uint i)
    {
        at(i).left = spare_;
        spare_ = i;
        ++spares_;
    }

    void freeAll(uint tree)
    {
        if (!tree)
            return;
        freeAll(at(tree).left);
        freeAll(at(tree).right);
        free(tree);
    }

    // `tree`'s segments that start before `key`, and the others.
    void split(uint tree, ulong key, out uint below, out uint rest)
    {
        if (!tree)
            return;
        uint inner;
        if (at(tree).from < key)
        {
            split(at(tree).right, key, inner, rest);
            at(tree).right = inner;
            below = tree;
        }
        else
        {
            split(at(tree).left, key, below, inner);
            at(tree).left = inner;
            rest = tree;
        }
    }

    // Two trees, every segment of `low` before every one of `high`.
    uint merge(uint low, uint high)
    {
        if (!low || !high)
            return low ? low : high;
        if (at(low).priority > at(high).priority)
        {
            at(low).right = merge(at(low).right, high);
            return low;
        }
        at(high).left = merge(low, at(high).left);
        return high;
    }

    uint highest(uint tree) const
    {
        while (tree && at(tree).right)
            tree = at(tree).right;
        return tree;
    }

    uint lowest(uint tree) const
    {
        while (tree && at(tree).left)
            tree = at(tree).left;
        return tree;
    }

    void each(uint tree, ulong from, ulong to, scope void delegate(in Node) @safe pure nothrow @nogc f) const
    {
        if (!tree)
            return;
        const n = at(tree);
        if (n.from > from)
            each(n.left, from, to, f);
        if (n.from < to && n.to > from)
            f(n);
        if (n.from < to)
            each(n.right, from, to, f);
    }
}

@("pointMap.segments")
@safe pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    PointMap map;
    scope (exit)
        map.dispose(Mallocator.instance);
    void retire(ulong from, ulong to, ulong point)
    {
        assert(map.reserve(Mallocator.instance));
        map.retire(from, to, point);
    }

    retire(0, 100, 3);
    assert(map.anyOutstanding(99, 200) && !map.anyOutstanding(100, 200));
    map.settle(0);
    assert(!map.anyOutstanding(0, 100) && map.lastPoint(50, 51) == 3 && map.lastPoint(100, 101) == 0);
    retire(40, 60, 7); // in the middle of a settled segment: three now
    assert(map.length == 3);
    assert(map.lastPoint(0, 40) == 3 && map.lastPoint(0, 41) == 7 && map.lastPoint(60, 100) == 3);
    assert(map.anyOutstanding(0, 41) && !map.anyOutstanding(0, 40) && !map.anyOutstanding(60, 100));
    map.settle(40);    // settled neighbours are one segment, at the later point
    assert(map.length == 1 && map.lastPoint(0, 1) == 7);
}

@("pointMap.modelOfUnits")
@safe pure nothrow
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    // Against an array of units: points never too early, none exactly where
    // none was retired, outstanding exact.
    enum units = 200;
    ulong[units] point;
    bool[units] out_;
    uint[2][] live; // the outstanding ranges
    PointMap map;
    scope (exit)
        map.dispose(Mallocator.instance);
    ulong state = 42, now;
    uint below(uint n)
    {
        state = state * 6364136223846793005UL + 1442695040888963407UL;
        return cast(uint)((state >> 33) % n);
    }

    foreach (_; 0 .. 20_000)
    {
        const from = below(units), to = from + 1 + below(units - from < 20 ? units - from : 20);
        bool any;
        ulong last;
        foreach (u; from .. to)
        {
            any |= out_[u];
            last = point[u] > last ? point[u] : last;
        }
        assert(map.anyOutstanding(from, to) == any);
        const got = map.lastPoint(from, to);
        assert(got >= last && (got == 0) == (last == 0) && got <= now);
        if (!any && below(2))
        {
            assert(map.reserve(Mallocator.instance));
            map.retire(from, to, ++now);
            point[from .. to] = now;
            out_[from .. to] = true;
            live ~= [from, to];
        }
        else if (live.length)
        {
            const k = below(cast(uint) live.length);
            map.settle(live[k][0]);
            out_[live[k][0] .. live[k][1]] = false;
            live[k] = live[$ - 1];
            live.length -= 1;
        }
        assert(map.length <= 2 * live.length + 2 * (live.length + 1) + units / 2);
    }
}
