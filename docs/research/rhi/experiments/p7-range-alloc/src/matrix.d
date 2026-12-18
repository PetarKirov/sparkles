/**
The capability matrix (DbI guidelines §9.1): which optional primitives each
building block and composition has, computed by the same traits every
combinator uses. `p7-bench --matrix` prints it; `tests_matrix` asserts it
against `expectedMatrix`, the table in the README.
*/
module matrix;

import std.format : format;
import std.meta : AliasSeq;
import std.string : stripRight;

import range_alloc;

/// A clock for the matrix (never consulted).
struct StillClock
{
    ulong completed() const @safe pure nothrow @nogc => 0;
}

/// A factory for the matrix.
struct HeapFactory
{
    bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space) @safe pure nothrow @nogc
    {
        space = OffsetHeap!Bytes(base, 1 << 20, 16, 16);
        return true;
    }
}

/// A space for `Bound` with `release`.
struct TextureSpace
{
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => 1;
    void release(uint handle, Extent!Bytes e) @safe pure nothrow @nogc
    {
    }
}

alias Columns = AliasSeq!(
    BumpRange!Bytes,
    BitmapBlocks!256,
    OffsetHeap!Bytes,
    TlsfHeap!Bytes,
    Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes),
    FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes),
    StatsCollector!(OffsetHeap!Bytes),
    AllocatorList!(OffsetHeap!Bytes, HeapFactory),
    Retiring!(BitmapBlocks!(1, Slots), StillClock),
    FrameRing!(BumpRange!Bytes, 3, StillClock),
    Bound!(OffsetHeap!Bytes, TextureSpace),
);

static immutable columnNames = [
    "Bump", "Bitmap", "Offset", "Tlsf", "Segreg", "Fallbk", "Stats", "List", "Retire", "Ring", "Bound*",
];

/// The matrix as text: a row per optional primitive.
string capabilityMatrix() @safe pure
{
    string row = format("%-16s", "primitive");
    foreach (n; columnNames)
        row ~= format("%-8s", n);
    string s = row.stripRight ~ "\n";
    static foreach (prim; optionalPrimitives)
    {{
        row = format("%-16s", prim);
        static foreach (A; Columns)
            row ~= format("%-8s", has!(A, prim) ? "yes" : "-");
        s ~= row.stripRight ~ "\n";
    }}
    return s;
}

// `Bound` hands out `Placed`, not extents: its primitives are probed by name.
private template has(A, string prim)
{
    static if (isRangeAllocator!A)
        enum has = hasPrimitive!(A, prim);
    else
        enum has = __traits(hasMember, A, prim);
}

static immutable expectedMatrix =
`primitive       Bump    Bitmap  Offset  Tlsf    Segreg  Fallbk  Stats   List    Retire  Ring    Bound*
alignedAllocate yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes
goodAllocSize   yes     yes     yes     yes     yes     -       yes     -       yes     -       -
deallocate      yes     yes     yes     yes     yes     yes     yes     yes     yes     -       yes
deallocateAll   yes     yes     yes     yes     yes     yes     yes     yes     yes     -       -
owns            yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes
expand          yes     yes     yes     yes     yes     yes     yes     yes     yes     -       -
empty           yes     yes     yes     yes     yes     yes     yes     yes     yes     -       yes
allocateAll     yes     yes     yes     yes     -       -       yes     -       yes     -       -
available       yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes
`;
