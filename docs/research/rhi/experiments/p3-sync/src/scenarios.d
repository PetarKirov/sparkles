/**
The hazard corpus: each scenario is a producer and a consumer that the API's
contract says must be ordered, recorded with the synchronization the contract
asks for (`correct`) and with it removed (`none`) or too weak (`weak`, and
scenario-specific variants). One iteration records, submits, waits and checks
the consumer's result against the value the producer wrote in *this*
iteration; every stored value depends on the iteration, so a consumer that ran
early sees the previous one.

A scenario returns `true` when the result was right.
*/
module scenarios;

import core.stdc.string : memcpy;

import nga;
import harness;

alias Run = bool function(ref Ctx c, string variant, uint iteration) @system;

struct Scenario
{
    string id;
    string hazard; /// What is ordered, and how the contract orders it.
    string[] variants; /// `correct` first.
    Run run;
    bool needsComputeQueue;
}

/// Counts every iteration of every scenario in the process; the runner bumps
/// it. Seeds and counts derive from it, so no iteration can pass by reading
/// what an earlier iteration (of any scenario) left behind.
__gshared uint epoch;

/// The seed of an iteration (`salt` 0 or 1): never zero, never an earlier one.
private uint seedOf(uint iteration, uint salt = 0) nothrow @nogc @trusted => 0x1000 + epoch * 2 + salt;

/// A count in [1, 200] that differs from the previous iteration's.
private uint cycleOf() nothrow @nogc @trusted => 1 + (epoch * 37) % 200;

/// Every scenario, in table order.
immutable Scenario[] corpus = [
    Scenario("compute-raw", "compute writes X, compute reads X: barrier(compute, shaderWrite, compute, shaderRead)",
        ["correct", "none"], &computeRaw),
    Scenario("compute-war", "compute reads X late, compute overwrites X: barrier(compute, shaderRead, compute, shaderWrite)",
        ["correct", "none"], &computeWar),
    Scenario("compute-waw", "compute writes X late, compute writes X again: barrier(compute, shaderWrite, compute, shaderWrite)",
        ["correct", "none"], &computeWaw),
    Scenario("indirect-dispatch", "compute writes dispatch arguments: barrier(compute, shaderWrite, indirect, indirectRead)",
        ["correct", "none", "weak"], &indirectDispatch),
    Scenario("indirect-draw", "compute writes draw arguments: barrier(compute, shaderWrite, indirect, indirectRead)",
        ["correct", "none", "weak"], &indirectDraw),
    Scenario("index", "compute writes indices: barrier(compute, shaderWrite, indexInput, indexRead)",
        ["correct", "none", "weak"], &indexScenario),
    Scenario("vertex-pull", "compute writes data the vertex shader pulls: barrier(compute, shaderWrite, vertex, shaderRead)",
        ["correct", "none", "weak"], &vertexPull),
    Scenario("render-sample", "a render pass writes T, compute samples T: barrier(colorOutput, colorWrite, compute, shaderRead)",
        ["correct", "none", "weak"], &renderSample),
    Scenario("render-copy", "a render pass writes T, a copy reads T: barrier(colorOutput, colorWrite, transfer, transferRead)",
        ["correct", "none"], &renderCopy),
    Scenario("render-render", "a pass loads and overwrites what a pass wrote: barrier(colorOutput, colorWrite, colorOutput, colorRead | colorWrite)",
        ["correct", "none"], &renderRender),
    Scenario("copy-sample", "a copy writes T, compute samples T: barrier(transfer, transferWrite, compute, shaderRead)",
        ["correct", "none"], &copySample),
    Scenario("copy-copy", "a copy writes X, a copy reads X: barrier(transfer, transferWrite, transfer, transferRead)",
        ["correct", "none"], &copyCopy),
    Scenario("host-write", "the CPU overwrites data an in-flight submission reads: wait for its timeline point first",
        ["correct", "none"], &hostWriteScenario),
    Scenario("readback", "the CPU reads what the GPU wrote: barrier(…, host, hostRead), then wait for the timeline point",
        ["correct", "nowait", "nohostbarrier"], &readbackScenario),
    Scenario("descriptor-reuse", "the CPU rewrites a descriptor slot an in-flight submission reads: wait first",
        ["correct", "none"], &descriptorReuse),
    Scenario("alias", "texture B reuses texture A's memory: barrier on A's writes, then initializeTexture(B)",
        ["correct", "nobarrier", "noinit"], &aliasScenario),
    Scenario("timeline", "submission 2 reads what submission 1 wrote, same queue: wait for 1's timeline point",
        ["correct", "none"], &timelineScenario),
    Scenario("cross-queue", "a general-queue submission reads what a compute-queue one wrote: timeline wait",
        ["correct", "none"], &crossQueue, true),
];

// ---------------------------------------------------------------------------
// Compute → compute through GPU memory

private bool computeRaw(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seed = seedOf(iteration);
    auto cb = begin(c);
    fillCmd(c, cb, c.x, n, seed, c.sizes.work);
    if (variant == "correct")
        barrier(c, cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
    copyCmd(c, cb, c.x, c.y, n, 0, true);
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seed, cast(uint) i)) < 0;
}

private bool computeWar(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seedOld = seedOf(iteration), seedNew = seedOf(iteration, 1);
    hostWrite(c, c.x, n);
    foreach (i; 0 .. n) c.x.cpu[i] = fillValue(seedOld, i); // before submission: no hazard
    auto cb = begin(c);
    copyCmd(c, cb, c.x, c.y, n, c.sizes.work); // reads X late
    if (variant == "correct")
        barrier(c, cb, Stage.compute, Access.shaderRead, Stage.compute, Access.shaderWrite);
    fillCmd(c, cb, c.x, n, seedNew, 0); // overwrites X at once
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seedOld, cast(uint) i)) < 0;
}

private bool computeWaw(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seedA = seedOf(iteration), seedB = seedOf(iteration, 1);
    auto cb = begin(c);
    fillCmd(c, cb, c.x, n, seedA, c.sizes.work); // writes late
    if (variant == "correct")
        barrier(c, cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderWrite);
    fillCmd(c, cb, c.x, n, seedB, 0); // writes at once, must win
    barrier(c, cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
    copyCmd(c, cb, c.x, c.y, n); // to host-cached memory, for the check
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seedB, cast(uint) i)) < 0;
}

// ---------------------------------------------------------------------------
// Compute → the fixed-function front end and the vertex stage

/// The consumer barrier for arguments/indices/vertex data, per variant.
private void frontEndBarrier(ref Ctx c, CommandBuffer* cb, string variant, Stage stage, Access access)
{
    if (variant == "correct")
        barrier(c, cb, Stage.compute, Access.shaderWrite, stage, access);
    else if (variant == "weak")
        // Ordered against a later stage than the consumer's, or the right
        // stage with the wrong access: compute → compute/fragment, shaderRead.
        barrier(c, cb, Stage.compute, Access.shaderWrite,
            stage == Stage.vertex ? Stage.fragment : Stage.compute, Access.shaderRead);
}

private bool indirectDispatch(ref Ctx c, string variant, uint iteration)
{
    // Group counts cycle so that the previous iteration's count always differs.
    const uint groupCount = cycleOf();
    const stamp = seedOf(iteration);
    auto cb = begin(c);
    fillCmd(c, cb, c.args, 3, groupCount, c.sizes.work * 4, 1);
    frontEndBarrier(c, cb, variant, Stage.indirect, Access.indirectRead);
    bindPso(cb, c.mark);
    dispatchIndirect(cb, root(c, P3Root(dst: c.y.gpu, count: 256 * 64, seed: stamp)), c.args.range(0, 3));
    c.track.read(cb, c.args.range(0, 3), Stage.indirect, Access.indirectRead, "dispatchIndirect (arguments)");
    c.track.write(cb, c.y.range(0, 256 * 64), Stage.compute, Access.shaderWrite, "markMain (dst)");
    hostBarrier(c, cb);
    submitWait(c, cb);
    const marked = groupCount * 64;
    const y = fetch(c, c.y, marked + 1);
    return firstMismatch(y[0 .. marked], i => stamp) < 0 && y[marked] != stamp;
}

/// An 8×8 render pass for the vertex-stage consumers; nothing is rasterized.
private void vertexPass(ref Ctx c, CommandBuffer* cb, scope void delegate() draws)
{
    c.track.textureAccess(cb, c.small, Stage.colorOutput, Access.colorWrite, true, "vertex pass (color)");
    ColorAttachment[1] colors = [ColorAttachment(renderView: c.smallView, load: LoadOp.clear)];
    beginRenderPass(cb, RenderingDesc(colors: colors[]));
    bindPso(cb, c.vertexMark);
    draws();
    endRenderPass(cb);
}

private bool indirectDraw(ref Ctx c, string variant, uint iteration)
{
    const uint vertexCount = 3 * cycleOf();
    const stamp = seedOf(iteration);
    auto cb = begin(c);
    fillCmd(c, cb, c.args, 4, vertexCount, c.sizes.work * 4, 2);
    frontEndBarrier(c, cb, variant, Stage.indirect, Access.indirectRead);
    vertexPass(c, cb, () => drawIndirect(cb, root(c, P3Root(dst: c.y.gpu, seed: stamp, mode: 0)), c.args.range(0, 4)));
    c.track.read(cb, c.args.range(0, 4), Stage.indirect, Access.indirectRead, "drawIndirect (arguments)");
    c.track.write(cb, c.y.range(0, 600), Stage.vertex, Access.shaderWrite, "vertexMain (marks)");
    hostBarrier(c, cb);
    submitWait(c, cb);
    const y = fetch(c, c.y, vertexCount + 1);
    return firstMismatch(y[0 .. vertexCount], i => stamp) < 0 && y[vertexCount] != stamp;
}

private bool indexScenario(ref Ctx c, string variant, uint iteration)
{
    // `count` indices into a pool of 2·count vertices; (i·7 + seed) mod pool is
    // a different set every iteration.
    const uint count = (c.sizes.elements / 2) / 3 * 3, pool = c.sizes.elements;
    const seed = seedOf(iteration) * 3, stamp = seedOf(iteration);
    auto cb = begin(c);
    fillCmd(c, cb, c.x, count, seed, c.sizes.work, 3, pool);
    frontEndBarrier(c, cb, variant, Stage.indexInput, Access.indexRead);
    vertexPass(c, cb, () => drawIndexed(cb, root(c, P3Root(dst: c.y.gpu, seed: stamp, mode: 0)), c.x.range(0, count),
        IndexType.uint32, count));
    c.track.read(cb, c.x.range(0, count), Stage.indexInput, Access.indexRead, "drawIndexed (indices)");
    c.track.write(cb, c.y.range(0, pool), Stage.vertex, Access.shaderWrite, "vertexMain (marks)");
    hostBarrier(c, cb);
    submitWait(c, cb);
    const y = fetch(c, c.y, pool);
    foreach (uint i; 0 .. count)
        if (y[(i * 7 + seed) % pool] != stamp)
            return false;
    return true;
}

private bool vertexPull(ref Ctx c, string variant, uint iteration)
{
    const uint n = c.sizes.elements / 3 * 3;
    const seed = seedOf(iteration);
    auto cb = begin(c);
    fillCmd(c, cb, c.x, n, seed, c.sizes.work);
    frontEndBarrier(c, cb, variant, Stage.vertex, Access.shaderRead);
    vertexPass(c, cb, () => draw(cb, root(c, P3Root(src: c.x.gpu, dst: c.y.gpu, mode: 1)), n));
    c.track.read(cb, c.x.range(0, n), Stage.vertex, Access.shaderRead, "vertexMain (pulled data)");
    c.track.write(cb, c.y.range(0, n), Stage.vertex, Access.shaderWrite, "vertexMain (dst)");
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seed, cast(uint) i)) < 0;
}

// ---------------------------------------------------------------------------
// Render passes, copies and sampling

private uint texels(ref Ctx c) => c.sizes.textureWidth * c.sizes.textureWidth;

private bool renderSample(ref Ctx c, string variant, uint iteration)
{
    const seed = seedOf(iteration) | 0xff000000u;
    auto cb = begin(c);
    renderCmd(c, cb, c.target, c.targetView, seed, c.sizes.fragmentWork);
    if (variant == "correct")
        barrier(c, cb, Stage.colorOutput, Access.colorWrite, Stage.compute, Access.shaderRead);
    else if (variant == "weak") // the fragment stage, where a draw would sample; the consumer is compute
        barrier(c, cb, Stage.colorOutput, Access.colorWrite, Stage.fragment, Access.shaderRead);
    sampleCmd(c, cb, Slot.target, c.y);
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, texels(c)), i => seed) < 0;
}

private bool renderCopy(ref Ctx c, string variant, uint iteration)
{
    const seed = seedOf(iteration) | 0xff000000u;
    auto cb = begin(c);
    renderCmd(c, cb, c.target, c.targetView, seed, c.sizes.fragmentWork);
    if (variant == "correct")
        barrier(c, cb, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
    copyTextureToMemory(c, cb, c.target, c.y.range(0, texels(c)));
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, texels(c)), i => seed) < 0;
}

private bool renderRender(ref Ctx c, string variant, uint iteration)
{
    const seedA = seedOf(iteration) | 0xff000000u, seedB = seedOf(iteration, 1) | 0xff000000u;
    auto cb = begin(c);
    renderCmd(c, cb, c.target, c.targetView, seedA, c.sizes.fragmentWork); // slow
    if (variant == "correct")
        barrier(c, cb, Stage.colorOutput, Access.colorWrite, Stage.colorOutput, Access.colorRead | Access.colorWrite);
    renderCmd(c, cb, c.target, c.targetView, seedB, 0, LoadOp.load); // fast, must win
    barrier(c, cb, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
    copyTextureToMemory(c, cb, c.target, c.y.range(0, texels(c)));
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, texels(c)), i => seedB) < 0;
}

private bool copySample(ref Ctx c, string variant, uint iteration)
{
    const seed = seedOf(iteration) | 0xff000000u;
    hostWrite(c, c.upload, texels(c));
    c.upload.cpu[0 .. texels(c)] = seed;
    auto cb = begin(c);
    copyMemoryToTexture(c, cb, c.upload.range(0, texels(c)), c.target);
    if (variant == "correct")
        barrier(c, cb, Stage.transfer, Access.transferWrite, Stage.compute, Access.shaderRead);
    sampleCmd(c, cb, Slot.target, c.y);
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, texels(c)), i => seed) < 0;
}

private bool copyCopy(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seed = seedOf(iteration);
    hostWrite(c, c.upload, n);
    foreach (i; 0 .. n) c.upload.cpu[i] = fillValue(seed, i);
    auto cb = begin(c);
    copyMemory(c, cb, c.upload.range(0, n), c.x.range(0, n));
    if (variant == "correct")
        barrier(c, cb, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
    copyMemory(c, cb, c.x.range(0, n), c.y.range(0, n));
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seed, cast(uint) i)) < 0;
}

// ---------------------------------------------------------------------------
// The CPU against in-flight GPU work

private bool hostWriteScenario(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seedOld = seedOf(iteration), seedNew = seedOf(iteration, 1);
    hostWrite(c, c.x, n);
    foreach (i; 0 .. n) c.x.cpu[i] = fillValue(seedOld, i);
    auto cb = begin(c);
    copyCmd(c, cb, c.x, c.y, n, c.sizes.work); // reads X late
    hostBarrier(c, cb);
    auto point = submitOnly(c, cb);
    if (variant == "correct")
        waitTimeline(c, point);
    hostWrite(c, c.x, n, "CPU write (next frame)");
    foreach (i; 0 .. n) c.x.cpu[i] = fillValue(seedNew, i); // the next frame's data
    finish(c);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seedOld, cast(uint) i)) < 0;
}

private bool readbackScenario(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seed = seedOf(iteration);
    auto cb = begin(c);
    fillCmd(c, cb, c.readback, n, seed, c.sizes.work);
    if (variant != "nohostbarrier")
        barrier(c, cb, Stage.compute, Access.shaderWrite, Stage.host, Access.hostRead);
    auto point = submitOnly(c, cb);
    if (variant != "nowait")
        waitTimeline(c, point);
    const ok = firstMismatch(fetch(c, c.readback, n), i => fillValue(seed, cast(uint) i)) < 0;
    finish(c);
    return ok;
}

private bool descriptorReuse(ref Ctx c, string variant, uint iteration)
{
    // Slot `reused` names texA (red) while this submission samples it, late.
    writeTextureDescriptor(c, Slot.reused, c.texA);
    auto cb = begin(c);
    sampleCmd(c, cb, Slot.reused, c.y, c.sizes.work);
    hostBarrier(c, cb);
    auto point = submitOnly(c, cb);
    if (variant == "correct")
        waitTimeline(c, point);
    writeTextureDescriptor(c, Slot.reused, c.texB); // the next frame's
    finish(c);
    return firstMismatch(fetch(c, c.y, texels(c)), i => colorA) < 0;
}

// ---------------------------------------------------------------------------
// Aliasing and submissions

private bool aliasScenario(ref Ctx c, string variant, uint iteration)
{
    const seedA = seedOf(iteration) | 0xff000000u, seedB = seedOf(iteration, 1) | 0xff000000u;
    hostWrite(c, c.upload, texels(c));
    c.upload.cpu[0 .. texels(c)] = seedB;
    auto cb = begin(c);
    initializeTexture(c, cb, c.aliasA);
    renderCmd(c, cb, c.aliasA, c.aliasAView, seedA, c.sizes.fragmentWork); // A's last use: slow writes
    if (variant != "nobarrier")
        barrier(c, cb, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferWrite);
    if (variant != "noinit")
        initializeTexture(c, cb, c.aliasB);
    copyMemoryToTexture(c, cb, c.upload.range(0, texels(c)), c.aliasB); // B's first use
    barrier(c, cb, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
    copyTextureToMemory(c, cb, c.aliasB, c.y.range(0, texels(c)));
    hostBarrier(c, cb);
    submitWait(c, cb);
    return firstMismatch(fetch(c, c.y, texels(c)), i => seedB) < 0;
}

private bool timelineScenario(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seed = seedOf(iteration);
    auto first = begin(c);
    fillCmd(c, first, c.x, n, seed, c.sizes.work);
    auto point = submitOnly(c, first);
    auto second = begin(c);
    copyCmd(c, second, c.x, c.y, n, 0, true);
    hostBarrier(c, second);
    submitOnly(c, second, variant == "correct" ? (&point)[0 .. 1] : null);
    finish(c);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seed, cast(uint) i)) < 0;
}

private bool crossQueue(ref Ctx c, string variant, uint iteration)
{
    const n = c.sizes.elements, seed = seedOf(iteration);
    auto first = begin(c, true);
    fillCmd(c, first, c.x, n, seed, c.sizes.work);
    auto point = submitCompute(c, first);
    auto second = begin(c);
    copyCmd(c, second, c.x, c.y, n, 0, true);
    hostBarrier(c, second);
    submitOnly(c, second, variant == "correct" ? (&point)[0 .. 1] : null);
    finish(c);
    return firstMismatch(fetch(c, c.y, n), i => fillValue(seed, cast(uint) i)) < 0;
}
