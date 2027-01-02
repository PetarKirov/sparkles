/**
The traces L2 and L3, S1's buffer half and S3
($(LINK2 ../../../../docs/specs/rhi/testing.md, testing), oracle 23), against a
CPU model of what the contract orders.

The model is written from RHS1, RHS4, RHS5 and RHQ4, and knows nothing of any
backend. It takes the submissions of a trace in the order they were accepted,
with what the host did between them, and says which access is the first error.
`sparkles.rhi.vulkan.seam_test` feeds it the same traces as the driver would
have been given them.

A broken twin never runs on a driver (RHI-D127). Here it only exists as data.
*/
module sparkles.rhi.hazard_test;

version (unittest):

import core.bitop : bsf;

import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.stages;
import sparkles.rhi.types : GpuRange;

/// A command of a trace: an access of `stage`, or a barrier.
struct Command
{
    bool isBarrier;
    GpuRange range;
    Stage stage, after;
    Access access, afterAccess;
    uint texture; /// Which texture of a trace the bytes are, from one; zero is memory.
    bool initializes; /// Whether the access is that texture's initialization.
    Part part; /// Of that texture.
    InPass inPass; /// Whether a render pass makes it to one of its attachments (RHS2).
}

/// What is accessed of a texture, all of it where nothing is said: levels of
/// layers, each with every aspect and every depth (RHI-D253).
struct Part
{
    uint firstLevel;
    uint levels = uint.max;
    uint firstLayer;
    uint layers = uint.max;
}

/// An attachment's access: the first of its pass, or a later one.
enum InPass : ubyte
{
    no,
    first,
    later,
}

/// An access made by `stage`.
Command touch(GpuRange range, Stage stage, Access access) @safe pure nothrow
    => Command(false, range, stage, Stage.none, access);

/// A barrier, as the API names it.
Command order(Stage before, Access beforeAccess, Stage after, Access afterAccess) @safe pure nothrow
    => Command(true, GpuRange.init, before, after, beforeAccess, afterAccess);

/// The accesses of one recorded command.
Command[] commandsOf(ref const CommandRecord record) @safe pure nothrow
{
    switch (record.kind)
    {
    default:
        assert(0, "the traces of oracle 23 use memory alone");
    case CommandKind.barrier:
        return [order(record.before, record.beforeAccess, record.after, record.afterAccess)];
    case CommandKind.copyMemory:
        return [touch(record.source, Stage.transfer, Access.transferRead),
            touch(record.destination, Stage.transfer, Access.transferWrite)];
    }
}

/// A point of the trace's timeline number `timeline`.
struct Point
{
    uint timeline;
    ulong value;
}

/// An accepted submission.
struct Job
{
    uint queue;
    Point completion;
    Point[] waits;
    Command[] commands;
}

/// What the contract says of a trace so far.
struct Model
{
@safe pure nothrow:
    private static struct Made
    {
        size_t job;
        Command what;
        size_t pass; /// The render pass whose attachment access it is, from one.
        Stage reached; /// Later stages of its queue it is ordered before.
        Stage carried; /// Of those, the ones reached from a barrier that named its stage and kind.
        Access[11] visible; /// To which kinds, by stage.
        size_t[] toHost; /// The jobs whose barriers made it visible to the host's reads.
    }

    private Job[] jobs;
    private bool[size_t][] covered; /// By job: those its waits, or earlier ones of its queue, cover.
    private Made[] accesses;
    private bool[size_t] certified; /// Jobs the host has observed.
    private size_t passes; /// How many render passes there were.
    Stage[uint] offered; /// By queue, where not a general one's.

    /// The jobs a reached `point` covers (RHQ4, RHS5).
    private bool[size_t] coveredBy(Point point)
    {
        bool[size_t] result;
        foreach (i, ref signaller; jobs)
        {
            if (signaller.completion.timeline != point.timeline || signaller.completion.value > point.value)
                continue;
            foreach (j; 0 .. i + 1)
                if (jobs[j].queue == signaller.queue)
                {
                    result[j] = true;
                    foreach (k; covered[j].byKey)
                        result[k] = true;
                }
        }
        return result;
    }

    /// Takes the next accepted submission, and returns how many pairs of its
    /// accesses and earlier ones race.
    size_t submit(Job job)
    {
        bool[size_t] reach;
        foreach (j, ref earlier; jobs)
            if (earlier.queue == job.queue)
                foreach (k; covered[j].byKey)
                    reach[k] = true;
        foreach (wait; job.waits)
            foreach (k; coveredBy(wait).byKey)
                reach[k] = true;
        jobs ~= job;
        covered ~= reach;
        const self = jobs.length - 1;

        size_t hazards;
        size_t pass; // the one begun last; a submission leaves none open
        foreach (ref command; job.commands)
        {
            if (command.isBarrier)
            {
                applyBarrier(self, command);
                continue;
            }
            if (command.inPass == InPass.first || command.inPass && !pass)
                pass = ++passes;
            const of = command.inPass ? pass : 0;
            foreach (ref earlier; accesses)
                // A pass orders its attachment accesses, each one's writes visible
                // to the next, and nothing else it does (RHS2).
                if (!of || earlier.pass != of)
                    hazards += !agree(earlier, command, self);
            accesses ~= Made(self, command, of);
        }
        return hazards;
    }

    private void applyBarrier(size_t self, ref const Command barrier)
    {
        const queue = jobs[self].queue;
        const known = queue in offered;
        const has = known is null ? offeredStages(QueueKind.general, true) : *known;
        const first = effectiveScope(barrier.stage, barrier.access, has, BarrierSide.before);
        const second = effectiveScope(barrier.after, barrier.afterAccess, has, BarrierSide.after);
        if (first.empty || second.empty)
            return;
        const before = withEarlier(first.stages);
        foreach (ref made; accesses)
        {
            if (jobs[made.job].queue != queue || !((made.what.stage | made.reached) & before))
                continue;
            made.reached |= withLater(second.stages);
            // A kind it reads by is not one it writes by, and makes nothing available.
            const names = first.stages & made.what.stage && first.accesses & made.what.access & writeKinds;
            if (!names && !(made.carried & before))
                continue;
            made.carried |= withLater(second.stages);
            foreach (stage, ref visible; made.visible)
                if (second.stages & (1UL << stage))
                    visible |= second.accesses;
            if (second.accesses & Access.hostRead)
                made.toHost ~= self;
        }
    }

    /// Whether `later`, of job `self`, may follow `earlier` (RHS1's table).
    private bool agree(ref const Made earlier, ref const Command later, size_t self) const
    {
        if (!overlap(earlier.what, later) || !(writes(earlier.what) || writes(later)))
            return true;
        if (earlier.job in covered[self])
            return true;
        if (jobs[earlier.job].queue != jobs[self].queue || !(earlier.reached & later.stage))
            return false;
        return !writes(earlier.what) || (earlier.visible[bsf(later.stage)] & later.access) == later.access;
    }

    /// The host observes `point` reached: a query or a wait returned it.
    void observe(Point point)
    {
        foreach (job; coveredBy(point).byKey)
            certified[job] = true;
    }

    /// Whether the host may write `range`, or reuse it (RHS4, RHG7).
    bool hostMayWrite(GpuRange range) const
    {
        foreach (ref made; accesses)
            if (overlap(made.what.range, range) && made.job !in certified)
                return false;
        return true;
    }

    /// Whether the host may read `range` (RHS3): it has observed each write, and a
    /// barrier to the host that carries it.
    bool hostMayRead(GpuRange range) const
    {
        foreach (ref made; accesses)
        {
            if (!overlap(made.what.range, range) || !writes(made.what))
                continue;
            bool carried;
            foreach (job; made.toHost)
                carried |= (job in certified) !is null;
            if (made.job !in certified || !carried)
                return false;
        }
        return true;
    }
}

private @safe pure nothrow @nogc
{
    bool overlap(GpuRange a, GpuRange b) => a.address < b.address + b.size && b.address < a.address + a.size;

    /// Whether two accesses share a byte or a subresource. Different textures do
    /// wherever their bytes overlap (RHM9).
    bool overlap(ref const Command a, ref const Command b)
    {
        static bool meet(ulong first, ulong count, ulong other, ulong others)
            => first < other + others && other < first + count;

        return a.texture && a.texture == b.texture
            ? meet(a.part.firstLevel, a.part.levels, b.part.firstLevel, b.part.levels)
                && meet(a.part.firstLayer, a.part.layers, b.part.firstLayer, b.part.layers)
            : overlap(a.range, b.range);
    }

    enum Access writeKinds = Access.transferWrite | Access.shaderWrite | Access.colorWrite | Access.depthStencilWrite;

    bool writes(ref const Command command) => (command.access & writeKinds) != 0;
}

private:

enum GpuRange X = { address: 4096, size: 256 };
enum GpuRange elsewhere = { address: 65_536, size: 256 };

Command[] copyTo(GpuRange range) @safe pure nothrow => [touch(range, Stage.transfer, Access.transferWrite)];

Command[] dispatchWrites(GpuRange range) @safe pure nothrow => [touch(range, Stage.compute, Access.shaderWrite)];

Command[] dispatchReads(GpuRange range) @safe pure nothrow => [touch(range, Stage.compute, Access.shaderRead)];

/// The hazards of `jobs`, one after another.
size_t hazards(Job[] jobs...) @safe pure nothrow
{
    Model model;
    size_t n;
    foreach (job; jobs)
        n += model.submit(job);
    return n;
}

/// S1's buffer half: what RHS1's table asks for, and each part removed.
@("rhi.hazard.S1")
@safe pure nothrow unittest
{
    size_t run(Command[] first, Command barrier, Command[] second)
        => hazards(Job(0, Point(0, 1), null, first ~ barrier ~ second));

    Command between(Access before, Access after) => order(Stage.compute, before, Stage.compute, after);

    alias w = dispatchWrites, r = dispatchReads;
    assert(run(w(X), between(Access.shaderWrite, Access.shaderRead), r(X)) == 0);
    assert(run(w(X), between(Access.none, Access.shaderRead), r(X)) == 1);
    assert(run(w(X), between(Access.shaderWrite, Access.none), r(X)) == 1);
    assert(run(w(X), between(Access.none, Access.none), r(X)) == 1);
    assert(run(r(X), between(Access.none, Access.none), w(X)) == 0, "a read needs only the order");
    assert(run(w(X), between(Access.shaderWrite, Access.shaderWrite), w(X)) == 0);
    assert(run(w(X), between(Access.none, Access.none), w(X)) == 1);
    assert(run(w(X), between(Access.none, Access.none), r(elsewhere)) == 0);
    assert(run(r(X), order(Stage.transfer, Access.none, Stage.compute, Access.none), w(X)) == 1);

    // Execution reaches logically later stages; visibility does not.
    const toVertex = order(Stage.compute, Access.shaderWrite, Stage.vertex, Access.shaderRead);
    assert(run(w(X), toVertex, [touch(X, Stage.fragment, Access.shaderRead)]) == 1);
    assert(run(w(X), toVertex, [touch(X, Stage.vertex, Access.shaderRead)]) == 0);
    // A chain carries a write made available by its first barrier.
    assert(hazards(Job(0, Point(0, 1), null, w(X) ~ toVertex
        ~ order(Stage.fragment, Access.none, Stage.transfer, Access.transferRead)
        ~ touch(X, Stage.transfer, Access.transferRead))) == 0);
    // A barrier that does not share a stage with that one begins a chain of its
    // own, and names no access.
    assert(run(w(X) ~ order(Stage.compute, Access.shaderWrite, Stage.transfer, Access.none),
        between(Access.none, Access.shaderRead), r(X)) == 1);
}

/// After an access that reads and writes, a barrier that names the read kind alone
/// makes nothing available: the write is never seen.
@("rhi.hazard.S1.readAndWrite")
@safe pure nothrow unittest
{
    size_t run(Command first, Command barrier, Command second)
        => hazards(Job(0, Point(0, 1), null, [first, barrier, second]));

    enum Access r = Access.shaderRead, w = Access.shaderWrite;
    const both = touch(X, Stage.compute, r | w), read = touch(X, Stage.compute, r);
    assert(run(both, order(Stage.compute, r, Stage.compute, r), read) == 1);
    assert(run(both, order(Stage.compute, w, Stage.compute, r), read) == 0);
    // The write of `both` after a read is ordered by any barrier, but not its
    // read after a write.
    assert(run(read, order(Stage.compute, Access.none, Stage.compute, Access.none), both) == 0);
    assert(run(both, order(Stage.compute, w, Stage.compute, w), both) == 1);
    assert(run(both, order(Stage.compute, w, Stage.compute, r | w), both) == 0);
}

/// ditto: a pass that loads its target, which is then sampled.
@("rhi.hazard.S1.loadedTarget")
@safe pure nothrow unittest
{
    size_t run(Access named) => hazards(Job(0, Point(0, 1), null, [
        touch(X, Stage.colorOutput, Access.colorRead | Access.colorWrite),
        order(Stage.colorOutput, named, Stage.fragment, Access.shaderRead),
        touch(X, Stage.fragment, Access.shaderRead)]));

    assert(run(Access.colorRead) == 1);
    assert(run(Access.colorWrite) == 0 && run(Access.colorRead | Access.colorWrite) == 0);
}

/// A texture's accesses conflict by mip level and array layer, and those of two
/// textures by their bytes (RHI-D253).
@("rhi.hazard.subresources")
@safe pure nothrow unittest
{
    static Command write(Part part, uint texture = 1, GpuRange range = X)
    {
        auto command = touch(range, Stage.transfer, Access.transferWrite);
        command.texture = texture;
        command.part = part;
        return command;
    }

    static size_t run(Command first, Command second) => hazards(Job(0, Point(0, 1), null, [first, second]));

    enum all = Part.init, level1 = Part(1, 1, 0, 2), layer1 = Part(0, 2, 1, 1);
    assert(run(write(all), write(all)) == 1 && run(write(all), write(Part(3, 1, 5, 1))) == 1);
    assert(run(write(level1), write(layer1)) == 1, "level 1 of layer 1");
    assert(run(write(level1), write(Part(0, 1, 0, 2))) == 0 && run(write(layer1), write(Part(0, 2, 0, 1))) == 0);
    assert(run(write(Part(0, 1, 1, 1)), write(Part(1, 1, 0, 1))) == 0);
    // Of two textures the parts say nothing.
    assert(run(write(level1), write(Part(0, 1, 0, 2), 2)) == 1);
    assert(run(write(all), write(all, 2, elsewhere)) == 0);
}

/// Oracle 25's passes: one orders its own attachment accesses and nothing else
/// (RHS2).
@("rhi.hazard.passes")
@safe pure nothrow unittest
{
    static Command at(InPass inPass, Access access)
    {
        auto command = touch(X, Stage.colorOutput, access);
        command.inPass = inPass;
        return command;
    }

    enum Access r = Access.colorRead, w = Access.colorWrite;
    Command[] loads() => [at(InPass.first, r), at(InPass.later, w)];
    Command[] clears() => [at(InPass.first, w), at(InPass.later, w), at(InPass.later, w)];
    static size_t run(Command[] commands) => hazards(Job(0, Point(0, 1), null, commands));
    static Command before(Access access)
        => order(Stage.transfer, Access.transferWrite, Stage.colorOutput, access);

    assert(run(loads) == 0 && run(clears) == 0);
    assert(run(copyTo(X) ~ before(r) ~ loads) == 1, "the store does not see the copy");
    assert(run(copyTo(X) ~ before(w) ~ loads) == 1, "nor here the load");
    assert(run(copyTo(X) ~ before(r | w) ~ loads) == 0);
    assert(run(copyTo(X) ~ before(w) ~ clears) == 0);
    // Two passes are not one, and a storage write is no attachment's.
    assert(run(clears ~ clears) == 9);
    auto stored = touch(elsewhere, Stage.fragment, Access.shaderWrite);
    assert(run([at(InPass.first, w), stored, at(InPass.later, w), stored, at(InPass.later, w)]) == 1);
    // What one submission leaves open no other goes on with.
    assert(hazards(Job(0, Point(0, 1), null, clears), Job(0, Point(0, 2), null, [at(InPass.later, w)])) == 3);
}

/// S3: what orders work of several queues, and what only seems to.
@("rhi.hazard.S3")
@safe pure nothrow unittest
{
    enum uint T = 0, U = 1, V = 2, W = 3;
    auto a = Job(0, Point(T, 1), null, dispatchWrites(X));
    auto through(uint queue, Point[] waits) => Job(queue, Point(U, 1), waits);
    auto reader(uint queue, Point[] waits, Command[] before = null)
        => Job(queue, Point(V, 1), waits, before ~ dispatchReads(X));

    // B on another queue waits for A, and C for B: A is ordered before C.
    assert(hazards(a, through(1, [Point(T, 1)]), reader(0, [Point(U, 1)])) == 0);
    assert(hazards(a, through(1, [Point(T, 1)]), reader(0, null)) == 1, "a queue alone orders nothing");
    assert(hazards(a, through(1, [Point(T, 1)]), Job(2, Point(W, 1), [Point(T, 1)]), reader(0, null)) == 1);

    // A later point of the same queue covers an earlier submission.
    auto b1 = Job(0, Point(T, 3), null, dispatchWrites(X)), b2 = Job(0, Point(T, 5));
    const barrier = order(Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
    assert(hazards(b1, b2, reader(1, [Point(T, 5)])) == 0);
    assert(hazards(b1, b2, reader(0, null, [barrier])) == 0);
    assert(hazards(b1, b2, reader(0, null)) == 1);
    assert(hazards(b1, b2, reader(1, null, [barrier])) == 1, "a barrier orders one queue only");

    // A wait serves every later submission of its queue.
    assert(hazards(a, through(1, [Point(T, 1)]), reader(1, null)) == 0);
    assert(hazards(a, through(1, null), reader(1, null)) == 1);
    // A signal of any timeline covers its queue's earlier submissions.
    assert(hazards(a, through(0, null), reader(1, [Point(U, 1)])) == 0);
    assert(hazards(a, through(0, null), reader(1, null)) == 1);
}

/// L2: an old texture read late on another queue, then a new one initialized
/// over part of its placement. Here as byte ranges; textures come in stage B.
@("rhi.hazard.L2")
@safe pure nothrow unittest
{
    enum uint T = 0, U = 1, V = 2;
    enum GpuRange old = { address: 1 << 20, size: 1 << 16 };
    enum Place { start, middle, lastByte, after, otherHeap }

    foreach (place; [Place.start, Place.middle, Place.lastByte, Place.after, Place.otherHeap])
        foreach (waits; [false, true])
            foreach (observed; [false, true])
            {
                GpuRange placed = { size: 1 << 16 };
                final switch (place)
                {
                case Place.start:
                    placed.address = old.address;
                    break;
                case Place.middle:
                    placed.address = old.address + old.size / 2;
                    break;
                case Place.lastByte:
                    placed.address = old.address + old.size - 1;
                    break;
                case Place.after:
                    placed.address = old.address + old.size;
                    break;
                case Place.otherHeap:
                    placed.address = old.address + (1 << 30);
                }
                Model model;
                // Queue 0 fills the old texture, and queue 1 reads it after that.
                assert(model.submit(Job(0, Point(T, 1), null, copyTo(old))) == 0);
                assert(model.submit(Job(1, Point(U, 1), [Point(T, 1)],
                    [touch(old, Stage.compute, Access.shaderRead)])) == 0);
                if (observed)
                    model.observe(Point(U, 1));
                // The old texture may go once observed, and only then.
                assert(model.hostMayWrite(old) == observed);
                const overlaps = place != Place.after && place != Place.otherHeap;
                const found = model.submit(Job(0, Point(V, 1), waits ? [Point(U, 1)] : null, copyTo(placed)));
                // Against the fill and the read: the observation changes neither.
                assert(found == (overlaps && !waits ? 2 : 0));
            }
}

/// L3, reuse: another queue writes Y over X's bytes, waiting for X's writer or not.
@("rhi.hazard.L3.reuse")
@safe pure nothrow unittest
{
    enum uint T = 0, U = 1;
    Model first()
    {
        Model model;
        assert(model.submit(Job(0, Point(T, 1), null, copyTo(X))) == 0);
        assert(!model.hostMayWrite(X));
        model.observe(Point(T, 1));
        assert(model.hostMayWrite(X), "so the range goes back to its arena");
        return model;
    }

    auto legal = first();
    assert(legal.submit(Job(1, Point(U, 1), [Point(T, 1)], copyTo(X))) == 0);
    auto broken = first();
    assert(broken.submit(Job(1, Point(U, 1), null, copyTo(X))) == 1);
    // A later point serves as well, and so does a barrier on the first queue.
    auto later = first();
    assert(later.submit(Job(0, Point(T, 2))) == 0);
    assert(later.submit(Job(1, Point(U, 1), [Point(T, 2)], copyTo(X))) == 0);
    auto sameQueue = first();
    const barrier = order(Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
    assert(sameQueue.submit(Job(0, Point(T, 2), null, barrier ~ copyTo(X))) == 0);
    auto unordered = first();
    assert(unordered.submit(Job(0, Point(T, 2), null, copyTo(X))) == 1);

    // What the host writes over X orders no device access either.
    auto overwritten = first();
    assert(overwritten.submit(Job(1, Point(U, 1), null, dispatchReads(X))) == 1);
    auto waited = first();
    assert(waited.submit(Job(1, Point(U, 1), [Point(T, 1)], dispatchReads(X))) == 0);
}

/// What the host may do about a point, and whether it proves it reached.
enum Look { query, wait, timeout, queryBelow, unrelated, failedWait }

private enum bool proves(Look look) = look == Look.query || look == Look.wait;

/// L3, device order: no observation orders W2's write, whenever it is made.
/// L3, host certificate: the host's own write needs one that proves the point.
@("rhi.hazard.L3.observations")
@safe pure nothrow unittest
{
    enum uint T = 0, U = 1, other = 7;
    static void look(Look how)(ref Model model)
    {
        static if (proves!how)
            model.observe(Point(T, 1));
        else static if (how == Look.queryBelow)
            model.observe(Point(T, 0));
        else static if (how == Look.unrelated)
            model.observe(Point(other, 1));
        // A timeout and a failed wait tell nothing.
    }

    static foreach (how; [Look.query, Look.wait, Look.timeout, Look.queryBelow, Look.unrelated, Look.failedWait])
    {{
        foreach (after; [false, true])
        {
            Model model;
            assert(model.submit(Job(0, Point(T, 1), null, copyTo(X))) == 0);
            if (!after)
                look!how(model);
            assert(model.submit(Job(1, Point(U, 1), null, copyTo(X))) == 1, "W2 races W1");
            if (after)
                look!how(model);
        }
        Model alone;
        assert(alone.submit(Job(0, Point(T, 1), null,
            copyTo(X) ~ order(Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead))) == 0);
        look!how(alone);
        assert(alone.hostMayWrite(X) == proves!how && alone.hostMayRead(X) == proves!how);
    }}

    // Without the barrier to the host the bytes may not be read, though they
    // may be written (RHS3, RHS4).
    Model bare;
    assert(bare.submit(Job(0, Point(T, 1), null, copyTo(X))) == 0);
    bare.observe(Point(T, 1));
    assert(bare.hostMayWrite(X) && !bare.hostMayRead(X));

    // Nor does a barrier to the host that names no read by it, or one to another stage.
    foreach (no; [order(Stage.transfer, Access.transferWrite, Stage.host, Access.none),
        order(Stage.transfer, Access.transferWrite, Stage.compute, Access.shaderRead)])
    {
        Model bareToo;
        assert(bareToo.submit(Job(0, Point(T, 1), null, copyTo(X) ~ no)) == 0);
        bareToo.observe(Point(T, 1));
        assert(!bareToo.hostMayRead(X));
    }

    // A later submission may bring the barrier. The host must have seen that one.
    assert(bare.submit(Job(0, Point(T, 2), null,
        [order(Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead)])) == 0);
    assert(!bare.hostMayRead(X));
    bare.observe(Point(T, 2));
    assert(bare.hostMayRead(X));
}
