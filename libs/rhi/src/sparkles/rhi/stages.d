/**
Pipeline stages and access kinds, and the scopes a barrier has on a queue
($(LINK2 ../../../../docs/specs/rhi/commands.md, commands and
synchronization), section 3).

A barrier's rules read its $(I effective) stages and access kinds: what it
names, less what its device and queue do not offer. Every backend and the debug
mode compute them here, before any widening to logically earlier or later
stages.
*/
module sparkles.rhi.stages;

import core.bitop : bsf;

import std.array : staticArray;

@safe pure nothrow @nogc:

/// What work a queue takes (RHQ1).
enum QueueKind : ubyte
{
    general,
    computeOnly,
    copyOnly,
}

/// Pipeline stages, in their logical order where they have one.
enum Stage : ulong
{
    none = 0,
    indirect = 1UL << 0,
    indexInput = 1UL << 1,
    vertex = 1UL << 2,
    task = 1UL << 3,
    mesh = 1UL << 4,
    depthStencilTests = 1UL << 5, /// The early tests, before `fragment`, and the late ones, after it.
    fragment = 1UL << 6,
    colorOutput = 1UL << 7,
    compute = 1UL << 8,
    transfer = 1UL << 9, /// Copies, blits, clears and initializations.
    host = 1UL << 10, /// The CPU: a barrier's destination before the CPU reads results (RHS3).
    allCommands = 1UL << 11, /// Every stage but `host`.
}

/// How a stage reads or writes memory.
enum Access : ulong
{
    none = 0,
    transferRead = 1UL << 0,
    transferWrite = 1UL << 1,
    shaderRead = 1UL << 2, /// Every read a shader makes, uniform reads included.
    shaderWrite = 1UL << 3,
    colorRead = 1UL << 4,
    colorWrite = 1UL << 5,
    depthStencilRead = 1UL << 6,
    depthStencilWrite = 1UL << 7,
    indirectRead = 1UL << 8,
    indexRead = 1UL << 9,
    hostRead = 1UL << 10, /// Valid only in a barrier's destination.
    descriptorRead = 1UL << 11,
}

/// Every stage that stands for itself: all but `allCommands`.
enum Stage singleStages = cast(Stage)((1UL << 11) - 1);

/// The side of a barrier a scope stands on.
enum BarrierSide : ubyte
{
    before,
    after,
}

/// The stages a queue of `kind` offers on a device with or without mesh shading.
Stage offeredStages(QueueKind kind, bool meshShading)
{
    final switch (kind)
    {
    case QueueKind.general:
        return meshShading ? singleStages : singleStages & ~(Stage.task | Stage.mesh);
    case QueueKind.computeOnly:
        return Stage.indirect | Stage.compute | Stage.transfer | Stage.host;
    case QueueKind.copyOnly:
        return Stage.transfer | Stage.host;
    }
}

/// The access kinds valid in at least one of `stages`, on `side` of a barrier.
Access validAccesses(Stage stages, BarrierSide side)
{
    enum Stage shaders = Stage.vertex | Stage.task | Stage.mesh | Stage.fragment | Stage.compute;
    Access valid;
    if (stages & Stage.indirect)
        valid |= Access.indirectRead;
    if (stages & Stage.indexInput)
        valid |= Access.indexRead;
    if (stages & shaders)
        valid |= Access.shaderRead | Access.shaderWrite | Access.descriptorRead;
    if (stages & Stage.colorOutput)
        valid |= Access.colorRead | Access.colorWrite;
    if (stages & Stage.depthStencilTests)
        valid |= Access.depthStencilRead | Access.depthStencilWrite;
    if (stages & Stage.transfer)
        valid |= Access.transferRead | Access.transferWrite;
    if ((stages & Stage.host) && side == BarrierSide.after)
        valid |= Access.hostRead;
    return valid;
}

/// One side of a barrier, as it takes effect on its queue.
struct BarrierScope
{
@safe pure nothrow @nogc:
    Stage stages; /// Single stages; `allCommands` is spelled out.
    Access accesses;
    /// Whether the barrier named `allCommands`, which a backend may lower to
    /// its own stage for all of them.
    bool namesAll;

    /// Whether this side names no stage: it orders and chains with nothing.
    bool empty() const => stages == Stage.none;
}

/**
The effective scope of one side of a barrier that names `stages` and
`accesses`, recorded for a queue that offers `offered`.
*/
BarrierScope effectiveScope(Stage stages, Access accesses, Stage offered, BarrierSide side)
{
    const bool all = (stages & Stage.allCommands) != 0;
    Stage named = stages & singleStages;
    if (all)
        named |= singleStages & ~Stage.host;
    const effective = named & offered;
    return BarrierScope(effective, accesses & validAccesses(effective, side), all);
}

/// A barrier to a stage the queue lacks names nothing on that side.
@("rhi.stages.effectiveScope.dropsWhatTheQueueLacks")
@safe pure nothrow @nogc unittest
{
    const compute = offeredStages(QueueKind.computeOnly, meshShading: true);
    const toFragment = effectiveScope(Stage.fragment, Access.shaderRead, compute, BarrierSide.after);
    assert(toFragment.empty && toFragment.accesses == Access.none);

    // A kind goes with the last stage that carried it.
    const mixed = effectiveScope(Stage.compute | Stage.colorOutput,
        Access.shaderWrite | Access.colorWrite, compute, BarrierSide.before);
    assert(mixed.stages == Stage.compute && mixed.accesses == Access.shaderWrite);

    const general = offeredStages(QueueKind.general, meshShading: false);
    assert(effectiveScope(Stage.mesh, Access.shaderRead, general, BarrierSide.after).empty);
    assert(!effectiveScope(Stage.mesh, Access.shaderRead,
        offeredStages(QueueKind.general, meshShading: true), BarrierSide.after).empty);
}

/// `allCommands` is every offered stage but the host, and takes no host read.
@("rhi.stages.effectiveScope.allCommands")
@safe pure nothrow @nogc unittest
{
    foreach (kind; [QueueKind.general, QueueKind.computeOnly, QueueKind.copyOnly].staticArray)
    {
        const offered = offeredStages(kind, meshShading: true);
        const s = effectiveScope(Stage.allCommands, cast(Access) ulong.max, offered, BarrierSide.after);
        assert(s.stages == (offered & ~Stage.host) && s.namesAll);
        assert(!(s.accesses & Access.hostRead));
    }
    const copy = offeredStages(QueueKind.copyOnly, meshShading: false);
    const s = effectiveScope(Stage.allCommands | Stage.host, cast(Access) ulong.max, copy, BarrierSide.after);
    assert(s.stages == (Stage.transfer | Stage.host));
    assert(s.accesses == (Access.transferRead | Access.transferWrite | Access.hostRead));
    // A host read makes nothing available: it is a destination only.
    assert(effectiveScope(Stage.host, Access.hostRead, copy, BarrierSide.before).accesses == Access.none);
}

/// The stages logically earlier than each single stage, itself included.
private immutable Stage[11] earlierStages = () {
    enum Stage geometry = Stage.indirect | Stage.indexInput | Stage.vertex | Stage.task | Stage.mesh;
    enum Stage raster = geometry | Stage.depthStencilTests | Stage.fragment;
    Stage[11] table;
    table[bsf(Stage.indirect)] = Stage.indirect;
    table[bsf(Stage.indexInput)] = Stage.indirect | Stage.indexInput;
    table[bsf(Stage.vertex)] = Stage.indirect | Stage.indexInput | Stage.vertex;
    table[bsf(Stage.task)] = Stage.indirect | Stage.task;
    table[bsf(Stage.mesh)] = Stage.indirect | Stage.task | Stage.mesh;
    table[bsf(Stage.depthStencilTests)] = raster; // the late tests follow `fragment`
    table[bsf(Stage.fragment)] = raster; // and the early ones precede it
    table[bsf(Stage.colorOutput)] = raster | Stage.colorOutput;
    table[bsf(Stage.compute)] = Stage.indirect | Stage.compute;
    table[bsf(Stage.transfer)] = Stage.transfer;
    table[bsf(Stage.host)] = Stage.host;
    return table;
}();

/// `stages` (single ones) with every stage logically earlier than one of them.
Stage withEarlier(Stage stages)
{
    Stage result;
    foreach (i, earlier; earlierStages)
        if (stages & (1UL << i))
            result |= earlier;
    return result;
}

/// `stages` (single ones) with every stage logically later than one of them.
Stage withLater(Stage stages)
{
    Stage result;
    foreach (i, earlier; earlierStages)
        if (earlier & stages)
            result |= cast(Stage)(1UL << i);
    return result;
}

/// Two barriers chain when the widened scopes meet (RHS1).
bool chains(Stage firstAfter, Stage nextBefore)
    => (withLater(firstAfter) & withEarlier(nextBefore)) != Stage.none;

///
@("rhi.stages.chains.followsTheLogicalOrder")
@safe pure nothrow @nogc unittest
{
    assert(chains(Stage.vertex, Stage.fragment));
    assert(chains(Stage.fragment, Stage.depthStencilTests) && chains(Stage.depthStencilTests, Stage.fragment));
    assert(!chains(Stage.fragment, Stage.vertex));
    assert(!chains(Stage.compute, Stage.transfer) && !chains(Stage.transfer, Stage.host));
    // `indirect` precedes both pipelines.
    assert(chains(Stage.indirect, Stage.compute) && chains(Stage.indirect, Stage.colorOutput));
    assert(!chains(Stage.none, singleStages));
}

/// Earlier and later are each other's converse.
@("rhi.stages.widening.isAnOrder")
@safe pure nothrow @nogc unittest
{
    foreach (i; 0 .. 11)
        foreach (j; 0 .. 11)
        {
            const a = cast(Stage)(1UL << i), b = cast(Stage)(1UL << j);
            assert(((withEarlier(b) & a) != 0) == ((withLater(a) & b) != 0));
        }
}

/// `chains` for every pair of stages, against the order of section 3 written out
/// by hand: a row is a barrier's `after`, a column the next one's `before`, both in
/// the order of `Stage`. The hazard model reads the library's table, so a wrong row
/// there would be wrong in both.
@("rhi.stages.chains.everyPair")
@safe pure nothrow @nogc unittest
{
    static immutable string[11] table = [
        // indirect, indexInput, vertex, task, mesh, depthStencilTests, fragment, colorOutput; compute; transfer; host
        "11111111100", // indirect: before the whole of a draw, and a dispatch
        "01100111000", // indexInput: a mesh draw has no index fetch
        "00100111000", // vertex
        "00011111000", // task
        "00001111000", // mesh
        "00000111000", // depthStencilTests: the early tests precede the fragment shader
        "00000111000", // fragment: and the late ones follow it
        "00000001000", // colorOutput
        "00000000100", // compute
        "00000000010", // transfer
        "00000000001", // host
    ];
    foreach (i, row; table)
        foreach (j, cell; row)
            assert(chains(cast(Stage)(1UL << i), cast(Stage)(1UL << j)) == (cell == '1'));
}
