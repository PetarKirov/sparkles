/**
What RHC6 asks of the ranges that a draw and an indirect command are given, and of
the records the GPU reads, judged from the values alone
($(LINK2 ../../../../docs/specs/rhi/testing.md, testing), oracle 9). The debug
mode reports the faults of a call and not those of a record (RHI-D270); no fault
here ever reaches a driver.
*/
module sparkles.rhi.arguments_test;

version (unittest):

import std.algorithm.iteration : map;
import std.array : array;
import std.range : iota;

import sparkles.rhi.types;

package(sparkles.rhi) @safe pure nothrow:

/// What is wrong with a range that a command is given, or with a record.
enum Fault : ubyte
{
    none,
    misaligned,
    tooShort,
    badStride,
    tooMany, /// Records, or workgroups in one dimension.
}

/// The most records of a draw, and the most workgroups in a dimension.
enum uint most = 65_535;

private uint widthOf(IndexType type) @nogc => type == IndexType.uint16 ? 2 : 4;

/// The indices that a direct draw reads. A count of zero reads none, wherever it
/// starts, and that is decided first (RHI-D267).
GpuRange indicesRead(GpuRange indices, IndexType type, ref const DrawIndexedDesc desc) @nogc
{
    if (desc.indexCount == 0 || desc.instanceCount == 0)
        return GpuRange(indices.address, 0);
    return GpuRange(indices.address + ulong(desc.firstIndex) * widthOf(type), ulong(desc.indexCount) * widthOf(type));
}

/// The bytes of each record, without those between them (RHI-D260).
GpuRange[] recordsRead(IndirectRange given, uint size)
{
    const ulong stride = given.stride ? given.stride : size;
    return iota(given.count).map!(i => GpuRange(given.arguments.address + i * stride, size)).array;
}

/// What is wrong with the index range of a direct draw.
Fault faultOf(GpuRange indices, IndexType type, ref const DrawIndexedDesc desc) @nogc
{
    if (indices.address % widthOf(type))
        return Fault.misaligned;
    const read = indicesRead(indices, type, desc);
    return read.size && read.address - indices.address + read.size > indices.size ? Fault.tooShort : Fault.none;
}

/// What is wrong with the arguments of an indirect command whose records are of
/// `size` bytes.
Fault faultOf(IndirectRange given, uint size) @nogc
{
    if (given.arguments.address % 4)
        return Fault.misaligned;
    if (given.stride % 4 || given.stride && given.stride < size)
        return Fault.badStride;
    if (given.count > most)
        return Fault.tooMany;
    const ulong stride = given.stride ? given.stride : size;
    return given.count && (given.count - 1) * stride + size > given.arguments.size ? Fault.tooShort : Fault.none;
}

/// What is wrong with a record of an indexed draw: it keeps to the range even
/// where it draws nothing (RHI-D270).
Fault faultOf(ref const DrawIndexedIndirectArguments record, GpuRange indices, IndexType type) @nogc
    => (ulong(record.firstIndex) + record.indexCount) * widthOf(type) > indices.size ? Fault.tooShort : Fault.none;

/// ditto: of a dispatch
Fault faultOf(ref const DispatchIndirectArguments record) @nogc
    => record.x > most || record.y > most || record.z > most ? Fault.tooMany : Fault.none;

/// Oracle 9's index ranges.
@("rhi.arguments.indices")
@safe pure nothrow @nogc unittest
{
    static Fault direct(uint first, uint count, uint instances, ulong size = 6, ulong address = 4096)
    {
        const DrawIndexedDesc desc = { indexCount: count, instanceCount: instances, firstIndex: first };
        return faultOf(GpuRange(address, size), IndexType.uint16, desc);
    }

    with (Fault)
    {
        assert(direct(0, 3, 1) == none && direct(1, 3, 1) == tooShort && direct(uint.max, 3, 1) == tooShort);
        // Over no bytes, and at an odd address.
        assert(direct(7, 0, 1, 0) == none && direct(0, 3, 0, 0) == none && direct(0, 3, 1, 0) == tooShort);
        assert(direct(7, 0, 1, 0, 4097) == misaligned && direct(0, 3, 0, 0, 4097) == misaligned);
    }

    static Fault record(uint first, uint count, uint instances, IndexType type = IndexType.uint16)
    {
        const DrawIndexedIndirectArguments given = { indexCount: count, instanceCount: instances, firstIndex: first };
        return faultOf(given, GpuRange(4096, 6), type);
    }

    with (Fault)
    {
        assert(record(0, 3, 1) == none && record(1, 3, 1) == tooShort && record(uint.max, 1, 1) == tooShort);
        // No work is no exception of a record's.
        assert(record(7, 0, 1) == tooShort && record(0, 4, 0) == tooShort);
        assert(record(3, 0, 1) == none && record(0, 3, 0) == none);
        assert(record(0, 1, 1, IndexType.uint32) == none && record(0, 2, 1, IndexType.uint32) == tooShort);
    }
}

/// Oracle 9's ranges of arguments, each fault and its twin one step inside, and
/// a dispatch's record.
@("rhi.arguments.records")
@safe pure nothrow unittest
{
    static Fault draws(uint count, ulong bytes, uint stride = 0, uint size = 20, ulong address = 4096)
        => faultOf(IndirectRange(GpuRange(address, bytes), count, stride), size);

    with (Fault)
    {
        assert(draws(1, 20) == none && draws(1, 19) == tooShort);
        assert(draws(1, 16, 12, 16) == badStride && draws(1, 16, 18, 16) == badStride && draws(1, 16, 16, 16) == none);
        assert(draws(2, 51, 32) == tooShort && draws(2, 52, 32) == none, "no gap after the last");
        assert(draws(1, 20, 64) == none, "nor of one record");
        assert(draws(most, 20UL * most) == none && draws(most + 1, 20UL * (most + 1)) == tooMany);
        assert(draws(1, 20, 0, 20, 4098) == misaligned && draws(1, 20, 0, 20, 4100) == none);
        // None needs nothing, which is decided before one is taken from the count;
        // its stride and its place are looked at all the same.
        assert(draws(0, 0) == none && draws(0, 0, 32) == none);
        assert(draws(0, 0, 12, 16) == badStride && draws(0, 0, 0, 20, 4098) == misaligned);

        static Fault groups(uint x, uint y, uint z)
        {
            const record = DispatchIndirectArguments(x, y, z);
            return faultOf(record);
        }

        assert(groups(0, most, 1) == none && groups(0, most + 1, 1) == tooMany && groups(1, 1, most + 1) == tooMany);
    }

    // Only what the records hold is read.
    assert(recordsRead(IndirectRange(GpuRange(4096, 84), 2, 64), 20) == [GpuRange(4096, 20), GpuRange(4160, 20)]);
    assert(recordsRead(IndirectRange(GpuRange(4096, 0), 0), 20) is null);
    const DrawIndexedDesc some = { indexCount: 3, firstIndex: 2 };
    assert(indicesRead(GpuRange(4096, 64), IndexType.uint32, some) == GpuRange(4104, 12));
}
