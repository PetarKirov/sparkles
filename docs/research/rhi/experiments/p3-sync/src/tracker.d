/**
A prototype of the "debug mode inside the RHI": a hazard tracker over address
ranges, fed by the commands the RHI records and by declarations of what each
shader reads and writes.

The backend knows the ranges of its own commands (copies, index and indirect
reads, attachments, texture copies) but not what a shader does through a GPU
pointer. Here the harness declares those (`fillCmd` writes `dst[0 .. count]`,
…), standing in for what an RHI could derive from typed roots: a root struct
whose pointer fields carry their access (`GpuPtr!(uint, write)`) and whose
counts bound them, walked by introspection at record time.

The model is synchronization validation's, reduced to this API:

$(UL
$(LI Every access is a record: a range, one stage, its access bits, whether it
    writes, the queue and timeline point of its submission.)
$(LI Command buffers log events at record time and are replayed at `submit`,
    in queue order, so a barrier also orders accesses of earlier submissions
    on the same queue.)
$(LI A barrier extends a record's execution scope by the logically later
    stages of `after` when the record's stage (or a stage it is already
    ordered before: chaining) is in `before`'s logically earlier stages, and
    makes a write visible to `afterAccess` when its access is in
    `beforeAccess`.)
$(LI RAW and WAW need the consumer's stage in scope and its access visible;
    WAR needs only the stage. A timeline wait on the producer's point orders
    and makes visible everything before it.)
$(LI The CPU: writing or reading a range needs the CPU to have waited for
    (observed) every submission that touched it; reading also needs a
    barrier to `Stage.host` with `Access.hostRead`. Descriptor slots are
    ranges of their own.)
$(LI Texture memory: `initializeTexture` is a write ordered after all prior
    commands but with no access made available (as in the backend), and a
    texture used after another texture wrote its memory, without an
    `initializeTexture` in between, is an error.))
*/
module tracker;

import std.format : format;
import std.stdio : stderr;

import nga;

/// A device-address range, or a synthetic one for textures and descriptor slots.
struct Range
{
    ulong lo, hi;
    bool overlaps(Range o) const pure nothrow @nogc @safe => lo < o.hi && o.lo < hi;
}

/// Ranges outside device memory: texture memory and descriptor slots.
enum ulong textureSpace = 1UL << 60, slotSpace = 2UL << 60;

private struct Record
{
    Range range;
    Stage stage;
    Access access;
    bool write;
    uint queue;
    const(TimelineSemaphore)* semaphore; /// The submission's completion point.
    ulong value;
    Stage scope_; /// Stages ordered after this access.
    Access visible; /// For writes: accesses it is visible to.
    bool hostVisible;
    string what;
}

private enum EventKind { access, barrier, initialize, useTexture }

private struct Event
{
    EventKind kind;
    Range range;
    Stage stage, after;
    Access access, afterAccess;
    bool write;
    const(Texture)* texture;
    string what;
}

/// Logical order: one graphics chain and one compute chain, both headed by
/// the indirect-argument stage; transfer and host stand alone.
private immutable Stage[] graphicsChain = [Stage.indirect, Stage.indexInput, Stage.vertex, Stage.task, Stage.mesh,
    Stage.depthStencilTests, Stage.fragment, Stage.colorOutput];
private immutable Stage[] computeChain = [Stage.indirect, Stage.compute];
private enum Stage allGpu = cast(Stage)((Stage.allCommands - 1) & ~Stage.host);

/// `stages` and every stage logically earlier (`earlier`) or later.
private Stage expand(Stage stages, bool earlier)
{
    if (stages & Stage.allCommands)
        return cast(Stage)(allGpu | (stages & Stage.host));
    Stage result = stages;
    foreach (chain; [graphicsChain, computeChain])
        foreach (i, s; chain)
            if (stages & s)
            {
                if (earlier) foreach (t; chain[0 .. i]) result |= t;
                else foreach (t; chain[i + 1 .. $]) result |= t;
            }
    return result;
}

/// Per-device tracker state.
struct Tracker
{
    bool enabled;
    ulong hazards;
    bool verbose;

    private Record[] records;
    private Event[][CommandBuffer*] logs;
    private ulong[const(TimelineSemaphore)*] observed; /// What the CPU has waited for.
    private const(Texture)*[ulong] owner; /// Texture memory: who last wrote or initialized it, by base.
    private const(Texture)*[uint] slots;
    private Range[const(Texture)*] textureRanges;

    void report(string message)
    {
        ++hazards;
        if (verbose)
            stderr.writeln("RHI debug: ", message);
    }

    // --- registration -----------------------------------------------------

    void texture(const(Texture)* t, ulong heapOffset, ulong size)
    {
        textureRanges[t] = Range(textureSpace + heapOffset, textureSpace + heapOffset + size);
    }

    Range textureRange(const(Texture)* t) => textureRanges[t];

    static Range slotRange(uint slot) => Range(slotSpace + slot, slotSpace + slot + 1);

    // --- recording --------------------------------------------------------

    void access(CommandBuffer* cb, Range r, Stage stage, Access a, bool write, string what)
    {
        if (enabled) logs[cb] ~= Event(EventKind.access, r, stage, Stage.none, a, Access.none, write, null, what);
    }

    void read(CommandBuffer* cb, GpuRange r, Stage stage, Access a, string what)
        => access(cb, toRange(r), stage, a, false, what);

    void write(CommandBuffer* cb, GpuRange r, Stage stage, Access a, string what)
        => access(cb, toRange(r), stage, a, true, what);

    /// A texture accessed by a command: its memory range, and the aliasing rule.
    void textureAccess(CommandBuffer* cb, const(Texture)* t, Stage stage, Access a, bool write, string what)
    {
        if (!enabled) return;
        logs[cb] ~= Event(EventKind.useTexture, textureRanges[t], stage, Stage.none, a, Access.none, write, t, what);
        access(cb, textureRanges[t], stage, a, write, what);
    }

    /// A shader read through a descriptor slot: the slot, then the texture it names at submission.
    void sampled(CommandBuffer* cb, uint slot, Stage stage, string what)
    {
        if (!enabled) return;
        access(cb, slotRange(slot), stage, Access.descriptorRead, false, what ~ " (descriptor)");
        logs[cb] ~= Event(EventKind.useTexture, Range(slot, slot), stage, Stage.none, Access.shaderRead, Access.none,
            false, null, what);
    }

    void barrier(CommandBuffer* cb, Stage before, Access beforeAccess, Stage after, Access afterAccess)
    {
        if (enabled) logs[cb] ~= Event(EventKind.barrier, Range.init, before, after, beforeAccess, afterAccess);
    }

    void initialize(CommandBuffer* cb, const(Texture)* t)
    {
        if (enabled) logs[cb] ~= Event(EventKind.initialize, textureRanges[t], Stage.none, Stage.none,
            Access.none, Access.none, true, t, "initializeTexture");
    }

    // --- submission -------------------------------------------------------

    void submit(CommandBuffer* cb, uint queue, const(TimelinePoint)[] waits, TimelinePoint completion)
    {
        if (!enabled) return;
        // A wait orders, and makes visible, everything its point covers.
        foreach (ref r; records)
            foreach (w; waits)
                if (r.semaphore is w.semaphore && r.value <= w.value)
                {
                    r.scope_ = cast(Stage)(allGpu);
                    r.visible = cast(Access) ulong.max;
                }
        foreach (ref e; logs.get(cb, null))
            replay(e, queue, completion);
        logs.remove(cb);
    }

    private void replay(ref Event e, uint queue, TimelinePoint completion)
    {
        final switch (e.kind)
        {
        case EventKind.access:
            check(e.range, e.stage, e.access, e.write, queue, e.what);
            records ~= Record(e.range, e.stage, e.access, e.write, queue, completion.semaphore, completion.value,
                Stage.none, Access.none, false, e.what);
            break;
        case EventKind.barrier:
            const before = expand(e.stage, true), after = expand(e.after, false);
            foreach (ref r; records)
            {
                if (r.queue != queue) continue; // a barrier orders one queue only
                if (!((r.stage & before) || (r.scope_ & before))) continue;
                r.scope_ |= after;
                if (r.write && ((r.access & e.access) || (r.visible & e.access)))
                {
                    r.visible |= e.afterAccess;
                    if ((e.after & Stage.host) && (e.afterAccess & Access.hostRead))
                        r.hostVisible = true;
                }
            }
            break;
        case EventKind.initialize:
            // The backend's barrier: all commands → all commands, no source access.
            foreach (ref r; records)
                if (r.queue == queue)
                    r.scope_ |= allGpu;
            check(e.range, Stage.allCommands, Access.none, true, queue, e.what);
            // …and the transition itself is ordered before, and visible to, every later command.
            records ~= Record(e.range, Stage.allCommands, Access.none, true, queue, completion.semaphore,
                completion.value, allGpu, cast(Access) ulong.max, false, e.what);
            owner[e.range.lo] = e.texture;
            break;
        case EventKind.useTexture:
            const(Texture)* t = e.texture;
            if (t is null) // through a descriptor slot
            {
                t = slots.get(cast(uint) e.range.lo, null);
                if (t is null) break;
                check(textureRanges[t], e.stage, e.access, false, queue, e.what);
                records ~= Record(textureRanges[t], e.stage, e.access, false, queue, completion.semaphore,
                    completion.value, Stage.none, Access.none, false, e.what);
            }
            const range = textureRanges[t];
            if (auto o = range.lo in owner)
                if (*o !is t)
                    report(format!"%s: texture used after another texture wrote its memory, without initializeTexture"(e.what));
            if (e.write)
                owner[range.lo] = t;
            break;
        }
    }

    private void check(Range range, Stage stage, Access a, bool write, uint queue, string what)
    {
        const stages = stage & Stage.allCommands ? allGpu : stage;
        foreach (ref r; records)
        {
            if (!r.range.overlaps(range) || (!r.write && !write)) continue;
            if ((r.semaphore in observed) && observed[r.semaphore] >= r.value) continue; // completed and waited for
            const ordered = (r.scope_ & stages) == stages;
            const visible = a == Access.none || (r.visible & a) == a;
            string kind;
            if (r.write && !write && !(ordered && visible)) kind = "READ_AFTER_WRITE";
            // WAW: ordered, and the earlier write made available (to anything).
            else if (r.write && write && !(ordered && (r.visible != Access.none || r.access == Access.none)))
                kind = "WRITE_AFTER_WRITE";
            else if (!r.write && write && !ordered) kind = "WRITE_AFTER_READ";
            if (kind)
            {
                report(format!"%s: %s after %s (queue %s → %s)"(what, kind, r.what, r.queue, queue));
                return;
            }
        }
    }

    // --- the CPU ----------------------------------------------------------

    void waited(TimelinePoint point)
    {
        if (!enabled) return;
        if (observed.get(point.semaphore, 0) < point.value)
            observed[point.semaphore] = point.value;
        // Fully observed records can no longer conflict on the GPU.
        Record[] live;
        foreach (r; records)
            if (observed.get(r.semaphore, 0) < r.value || r.write)
                live ~= r;
        records = live;
    }

    private bool observedDone(ref const Record r) => observed.get(r.semaphore, 0) >= r.value;

    void hostWrite(Range range, string what)
    {
        if (!enabled) return;
        foreach (ref r; records)
            if (r.range.overlaps(range) && !observedDone(r))
            {
                report(format!"%s: host write while %s may still run (its timeline point was not waited for)"(what, r.what));
                return;
            }
    }

    void hostRead(Range range, string what)
    {
        if (!enabled) return;
        foreach (ref r; records)
            if (r.write && r.range.overlaps(range))
            {
                if (!observedDone(r))
                    report(format!"%s: host read while %s may still run"(what, r.what));
                else if (!r.hostVisible)
                    report(format!"%s: host read of %s without a barrier to host/hostRead"(what, r.what));
                else
                    continue;
                return;
            }
    }

    /// A descriptor slot rewritten by the CPU now names `t`.
    void slot(uint index, const(Texture)* t)
    {
        if (!enabled) return;
        hostWrite(slotRange(index), "writeTextureDescriptor");
        slots[index] = t;
    }

    /// Forget everything (between scenarios, after the device idles).
    void reset()
    {
        records = null;
        logs = null;
        owner = null;
    }
}

Range toRange(GpuRange r) pure nothrow @nogc @trusted => Range(cast(ulong) r.gpu, cast(ulong) r.gpu + r.size);
