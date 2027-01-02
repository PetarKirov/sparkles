/**
The traces of oracle 23 that need no presenter and no debug mode, and the barriers
of oracle 25 that queues lower in part
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing)).

Each trace is a program and its twins. A correct twin runs on every driver with
the queues it needs, and the host compares what it left; then it is captured,
with the broken twins, and the model of `sparkles.rhi.trace_test` must find what
the specification says each of them owes. A broken twin is only captured
(RHI-D127). On a driver without the queues, the library is told that it has them,
so that the model judges every twin everywhere.
*/
module sparkles.rhi.vulkan.traces_test;

version (unittest):

import std.algorithm.iteration : filter, map;
import std.algorithm.sorting : sort;
import std.algorithm.comparison : equal;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.array : array;
import std.conv : text;
import std.range : iota;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.hazard_test : Command, order, touch;

import sparkles.rhi.trace_test : Findings;
import sparkles.rhi.vulkan.fixture_test : create, Gpu, Sink;
import sparkles.rhi.vulkan.hooks : Gate, NativeCommand;
import sparkles.rhi.vulkan.kit_test : whole;
import sparkles.rhi.vulkan.seam_test : contractOf;
import sparkles.rhi.vulkan.shaders_test : CorpusRoot;
import sparkles.rhi.vulkan.track_test : Queues, Reach, Track, Words;

private:

/// A twin, and what the model must find in it.
struct Twin
{
    string name;
    Findings owes;
}

/// A trace. `run` is given the twin's name.
struct Trace
{
    string name;
    void function(ref Track t, string twin) run;
    Twin[] twins;
    Queues queues; /// Besides the general one.
}

enum Findings race = { hazards: 1 };

/// Natively, every correct twin, on every GPU; one without the queues a trace needs
/// skips it, and says so.
static foreach (gpu; EnumMembers!Gpu)
    static foreach (trace; traces)
        @("rhi.vulkan.traces." ~ trace.name ~ "." ~ __traits(identifier, gpu))
        @system unittest
        {
            auto t = Track.make(gpu, Reach.native, trace.queues);
            foreach (_; 0 .. 3)
                foreach (twin; trace.twins)
                    if (twin.owes.clean)
                    {
                        trace.run(t, twin.name);
                        assert(t.verdict.clean, text(twin.name, ": ", t.verdict));
                    }
        }

/// Captured, every twin, against the model.
static foreach (trace; traces)
    @("rhi.vulkan.traces.model." ~ trace.name)
    @system unittest
    {
        auto t = Track.make(Gpu.lavapipe, Reach.captured, trace.queues);
        foreach (twin; trace.twins)
        {
            t.steps = null; // no twin shares memory with another
            trace.run(t, twin.name);
            assert(t.verdict == twin.owes, text(twin.name, ": ", t.verdict));
            assert(t.k.f.hooks.count("QueueSubmit2") == 0);
        }
    }

// ---------------------------------------------------------------------------
// The commands of a trace

enum uint count = 4096; // words

/// Writes `seed`'s values by a dispatch.
void write(ref Track t, CommandBuffer* c, Words to, uint seed, uint work = 200)
{
    bindPso(c, t.programs.fill);
    dispatch(c, t.root(CorpusRoot(destination: to.pointer, count: to.count, seed: seed, work: work),
        touch(to.range, Stage.none, Access.shaderWrite)), Uint32x3((to.count + 63) / 64, 1, 1));
}

/// Copies by a dispatch.
void copy(ref Track t, CommandBuffer* c, Words to, Words from, uint work = 0)
{
    bindPso(c, t.programs.copy);
    dispatch(c, t.root(CorpusRoot(source: from.pointer, destination: to.pointer, count: to.count, seed: t.seed,
        work: work, mode: 1), touch(from.range, Stage.none, Access.shaderRead),
        touch(to.range, Stage.none, Access.shaderWrite)), Uint32x3((to.count + 63) / 64, 1, 1));
}

uint valueOf(uint seed, size_t i) => seed * 0x9E37_79B1 + cast(uint) i;

enum compute = Stage.compute;

/// What a dispatch wrote, for the host (RHS3).
void toHost(CommandBuffer* c)
{
    barrier(c, compute, Access.shaderWrite, Stage.host, Access.hostRead);
}

/// The memory a run of a trace uses, which no earlier run did.
struct Places
{
    Words x; /// Of the GPU.
    Words y; /// The host reads it.

    static Places of(ref Track t)
    {
        return Places(t.words(count), t.words(count, MemoryType.readback));
    }
}


// ---------------------------------------------------------------------------
// The traces

immutable Trace[] traces = [
    // A write or a read, a barrier, and a write or a read.
    Trace("S1", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        auto source = t.words(count, MemoryType.cpuVisible);
        foreach (i, ref word; source.cpu)
            word = valueOf(seed, i);
        t.submit((c) {
            if (twin == "read, write" || twin == "read, write, no order")
            {
                copy(t, c, at.y, source, 200);
                if (twin == "read, write")
                    barrier(c, compute, Access.none, compute, Access.none);
                write(t, c, source, seed + 1, 0);
            }
            else if (twin == "write, write" || twin == "write, write, no access")
            {
                const bool kinds = twin == "write, write";
                write(t, c, at.y, seed + 1);
                barrier(c, compute, kinds ? Access.shaderWrite : Access.none, compute,
                    kinds ? Access.shaderWrite : Access.none);
                write(t, c, at.y, seed, 0);
            }
            else
            {
                write(t, c, at.x, seed);
                barrier(c, compute, twin == "no source" || twin == "neither" ? Access.none : Access.shaderWrite,
                    compute, twin == "no destination" || twin == "neither" ? Access.none : Access.shaderRead);
                copy(t, c, at.y, at.x);
            }
            toHost(c);
        });
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("write, read"), Twin("no source", race), Twin("no destination", race), Twin("neither", race),
        Twin("read, write"), Twin("read, write, no order", race), Twin("write, write"),
        Twin("write, write, no access", race)]),

    // A dispatch writes the root, the indices and the arguments of a draw.
    Trace("S2", (ref t, twin) {
        auto at = Places.of(t);
        enum uint vertices = 96;
        auto block = t.words(192);
        auto root = block[0 .. 64], indices = block[64 .. 64 + vertices], arguments = block[160 .. 165];
        const seed = t.seed;
        auto source = t.words(192, MemoryType.cpuVisible);
        *cast(CorpusRoot*) source.cpu.ptr = CorpusRoot(destination: at.y.pointer, seed: seed);
        foreach (uint i; 0 .. vertices)
            source.cpu[64 + i] = vertices - 1 - i;
        *cast(DrawIndexedIndirectArguments*) &source.cpu[160] = DrawIndexedIndirectArguments(vertices, 1);
        t.declare(root.range.address, [touch(root.range, Stage.none, Access.shaderRead),
            touch(at.y[0 .. vertices].range, Stage.none, Access.shaderWrite)]);
        auto target = Target.make(t);
        t.submit((c) {
            initializeTexture(c, target.texture);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.colorOutput, Access.colorWrite);
            copy(t, c, block, source, 200);
            auto stages = Stage.vertex | Stage.indexInput | Stage.indirect;
            auto kinds = Access.shaderRead | Access.indexRead | Access.indirectRead;
            if (twin == "no shader")
                stages &= ~Stage.vertex, kinds &= ~Access.shaderRead;
            else if (twin == "no index")
                stages &= ~Stage.indexInput, kinds &= ~Access.indexRead;
            else if (twin == "no indirect")
                stages &= ~Stage.indirect, kinds &= ~Access.indirectRead;
            barrier(c, compute, Access.shaderWrite, cast(Stage) stages, cast(Access) kinds);
            target.pass(c, {
                bindPso(c, t.programs.markVertices);
                drawIndexedIndirect(c, root.range.address, indices.range, IndexType.uint32,
                    IndirectRange(arguments.range));
            });
            barrier(c, Stage.vertex, Access.shaderWrite, Stage.host, Access.hostRead);
        });
        t.finish();
        t.expect(at.y[0 .. vertices], i => seed);
    }, [Twin("all"), Twin("no shader", race), Twin("no index", race), Twin("no indirect", race)]),

    // A dispatch of no workgroups writes nothing, whatever its root declares, and
    // one whose record says so is taken to (RHI-D259, RHI-D260).
    Trace("S2.empty", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        auto record = t.words(3, MemoryType.cpuVisible);
        record.cpu[] = [0, 1, 1];
        t.submit((c) {
            write(t, c, at.y, seed);
            const again = t.root(CorpusRoot(destination: at.y.pointer, count: count, seed: seed + 1),
                touch(at.y.range, Stage.none, Access.shaderWrite));
            if (twin == "a record of none")
                dispatchIndirect(c, again, record.range);
            else
                dispatch(c, again, Uint32x3(twin == "one workgroup", 1, 1));
            toHost(c);
        });
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("none"), Twin("one workgroup", race), Twin("a record of none", race)]),

    // Of two records the bytes between them are another's to write, while the
    // indices of a draw are read to the range's end (RHI-D260).
    Trace("S2.between", (ref t, twin) {
        auto at = Places.of(t);
        auto block = t.words(64, MemoryType.cpuVisible);
        block.cpu[] = 0;
        auto records = block[0 .. 21], indices = block[32 .. 40], written = twin == "the gap" ? block[5 .. 16]
            : twin == "a record" ? block[16 .. 21] : twin == "the last index" ? block[39 .. 40] : block[40 .. 64];
        foreach (first; [0, 16])
            *cast(DrawIndexedIndirectArguments*) &records.cpu[first] = DrawIndexedIndirectArguments(3, 1);
        const seed = t.seed;
        const root = t.root(CorpusRoot(destination: at.y.pointer, seed: seed),
            touch(at.y[0 .. 1].range, Stage.none, Access.shaderWrite));
        auto target = Target.make(t);
        t.submit((c) {
            initializeTexture(c, target.texture);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.colorOutput, Access.colorWrite);
            target.pass(c, {
                bindPso(c, t.programs.markVertices);
                drawIndexedIndirect(c, root, indices.range, IndexType.uint32, IndirectRange(records.range, 2, 64));
            });
            copyMemory(c, written.range, t.words(written.count).range);
            barrier(c, Stage.vertex, Access.shaderWrite, Stage.host, Access.hostRead);
        });
        t.finish();
        t.expect(at.y[0 .. 1], i => seed);
    }, [Twin("the gap"), Twin("past the indices"), Twin("a record", race), Twin("the last index", race)]),

    // The host rewrites a root once it has seen the point, while `submit` is
    // still in the driver, or before it has.
    Trace("S2.hostRoot", (ref t, twin) {
        import core.thread : Thread;

        auto at = Places.of(t);
        const seed = t.seed;
        auto memory = t.words(64, MemoryType.cpuVisible);
        auto root = cast(CorpusRoot*) memory.cpu.ptr;
        *root = CorpusRoot(destination: at.y.pointer, count: count, seed: seed);
        t.declare(memory.range.address, [touch(memory.range, Stage.none, Access.shaderRead),
            touch(at.y.range, Stage.none, Access.shaderWrite)]);
        auto c = t.begin();
        bindPso(c, t.programs.fill);
        dispatch(c, memory.range.address, Uint32x3(count / 64, 1, 1));
        toHost(c);
        t.end(c);
        const point = t.at(0, t.last[0] + 1);
        auto hooks = t.k.f.hooks;
        hooks.arm(Gate.submitReturned);
        auto submitter = new Thread({ cast(void) t.submit([c]); }).start();
        hooks.awaitArrival(Gate.submitReturned);
        if (twin == "seen")
            t.wait(point);
        t.hostWrites(memory.range);
        *root = CorpusRoot(destination: at.y.pointer, count: count, seed: seed + 1);
        hooks.release(Gate.submitReturned);
        submitter.join();
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("seen"), Twin("unseen", Findings(hostHazards: 1))]),

    // What orders the work of several queues, and what only seems to. A writes X
    // on queue 0, and C reads it.
    Trace("S3.through", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        const a = t.submit((c) { write(t, c, at.x, seed); }, 0);
        const b = t.submit((c) {}, 1, [a]);
        if (twin == "unrelated")
            t.submit((c) {}, 2, [a]);
        t.submit((c) { copy(t, c, at.y, at.x); toHost(c); }, 0, twin == "waits" ? [b] : null);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("waits"), Twin("no wait", race), Twin("unrelated", race)], Queues(compute: 2)),

    // A value nobody signals is reached with the next that somebody does, and a wait
    // for it covers nothing (RHI-D268). Queue 0 signals 2 first.
    Trace("S3.unsignalled", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        const first = t.last[0]++;
        const a = t.submit((c) { write(t, c, at.x, seed); }, 0);
        assert(a.value == first + 2);
        t.submit((c) { copy(t, c, at.y, at.x); toHost(c); }, 1, [t.at(0, twin == "its value" ? a.value : a.value - 1)]);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("its value"), Twin("the one before", race)], Queues(compute: 1)),

    Trace("S3.laterPoint", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        const uint reader = twin == "waits" || twin == "barrier of another queue";
        t.submit((c) { write(t, c, at.x, seed); }, 0);
        const b2 = t.submit((c) {}, 0);
        t.submit((c) {
            if (twin == "barrier" || twin == "barrier of another queue")
                barrier(c, compute, Access.shaderWrite, compute, Access.shaderRead);
            copy(t, c, at.y, at.x);
            toHost(c);
        }, reader, twin == "waits" ? [b2] : null);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("waits"), Twin("barrier"), Twin("nothing", race), Twin("barrier of another queue", race)],
        Queues(compute: 1)),

    Trace("S3.nextSubmission", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        const a = t.submit((c) { write(t, c, at.x, seed); }, 0);
        if (twin == "empty waits")
            t.submit((CommandBuffer*[]).init, 1, [a]);
        else
            t.submit((c) { write(t, c, t.words(64), seed); }, 1, twin == "waits" ? [a] : null);
        t.submit((c) { copy(t, c, at.y, at.x); toHost(c); }, 1);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("waits"), Twin("empty waits"), Twin("no wait", race)], Queues(compute: 1)),

    Trace("S3.prefix", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        t.submit((c) { write(t, c, at.x, seed); }, 0);
        const u = t.submit((CommandBuffer*[]).init, 0, null, t.other);
        t.submit((c) { copy(t, c, at.y, at.x); toHost(c); }, 1, twin == "waits" ? [u] : null);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("waits"), Twin("no wait", race)], Queues(compute: 1)),

    // The reader is recorded first, on another thread; the order is that of the
    // submission (RHQ2).
    Trace("S4", (ref t, twin) {
        import core.thread : Thread;

        auto at = Places.of(t);
        const seed = t.seed;
        auto target = Target.make(t);
        CommandBuffer* reader;
        // The thread has its queue's pool to itself until it is joined (RHC1).
        auto recording = new Thread({
            reader = t.begin();
            initializeTexture(reader, target.texture);
            barrier(reader, Stage.transfer, Access.transferWrite, Stage.colorOutput, Access.colorWrite);
            target.pass(reader, {
                bindPso(reader, t.programs.paint);
                draw(reader, t.root(CorpusRoot(source: at.x.pointer, mode: 1, width: Target.width),
                    touch(at.x.range, Stage.none, Access.shaderRead)), DrawDesc(3));
            });
            barrier(reader, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
            copyTextureToMemory(reader, at.y.range, target.texture, Target.region);
            barrier(reader, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
            t.end(reader);
        }).start();
        recording.join();
        auto writer = t.begin(), between = t.begin();
        write(t, writer, at.x, seed);
        t.end(writer);
        barrier(between, compute, Access.shaderWrite, twin == "vertex" ? Stage.vertex : Stage.fragment,
            Access.shaderRead);
        t.end(between);
        t.submit([writer, between, reader]);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("fragment"), Twin("vertex", race)]),

    // Invocations of two workgroups each take an element by an atomic addition.
    Trace("S5", (ref t, twin) {
        auto at = Places.of(t);
        auto counter = t.words(1);
        t.submit((c) {
            auto zero = t.words(1, MemoryType.cpuVisible);
            zero.cpu[0] = 0;
            copyMemory(c, counter.range, zero.range);
            barrier(c, Stage.transfer, Access.transferWrite, compute, Access.shaderRead | Access.shaderWrite);
            bindPso(c, t.programs.take);
            dispatch(c, t.root(CorpusRoot(source: counter.pointer, destination: at.y.pointer),
                touch(counter.range, Stage.none, Access.shaderRead | Access.shaderWrite),
                touch(at.y[0 .. 128].range, Stage.none, Access.shaderWrite)), Uint32x3(2, 1, 1));
            toHost(c);
        });
        t.finish();
        const taken = t.captured ? iota(0u, 128).array : at.y.cpu[0 .. 128].dup.sort.array;
        t.expect(at.y[0 .. 128], i => t.captured ? 0 : at.y.cpu[i]);
        assert(taken.equal(iota(0u, 128)), text(taken));
    }, [Twin("permutation")]),

    // Oracle 25's chains, which RHS1 orders: a write, a barrier to a stage that
    // does nothing between, and one on from that stage.
    Trace("chains", (ref t, twin) {
        enum T = Stage.transfer, none = Access.none;
        auto at = Places.of(t);
        const seed = t.seed;
        void start(CommandBuffer* c) { write(t, c, at.x, seed); barrier(c, compute, Access.shaderWrite, T, none); }
        void onward(CommandBuffer* c) { barrier(c, T, none, compute, Access.shaderRead); }
        void read(CommandBuffer* c) { copy(t, c, at.y, at.x); toHost(c); }
        void other(CommandBuffer* c) { barrier(c, Stage.vertex, none, Stage.fragment, none); }
        // A buffer of each of these.
        void run(bool split, void delegate(CommandBuffer*)[] parts...)
        {
            CommandBuffer*[] buffers;
            foreach (part; parts)
            {
                auto c = t.begin();
                part(c);
                t.end(c);
                buffers ~= c;
            }
            if (!split)
                t.submit(buffers);
            else
                foreach (c; buffers)
                    t.submit([c]);
        }

        const split = twin.endsWith("split");
        switch (twin)
        {
        case "chained":
            run(false, (c) { start(c); onward(c); read(c); });
            break;
        case "merged":
            run(false, (c) {
                write(t, c, at.x, seed);
                barrier(c, compute, Access.shaderWrite, compute, Access.shaderRead);
                read(c);
            });
            break;
        case "broken":
            run(false, (c) { start(c); barrier(c, Stage.vertex, none, compute, Access.shaderRead); read(c); });
            break;
        case "two buffers", "two buffers, split":
            run(split, &start, (c) { onward(c); read(c); });
            break;
        case "another first", "another first, split":
            run(split, &start, (c) { other(c); onward(c); read(c); });
            break;
        case "another last", "another last, split":
            run(split, &start, (c) { onward(c); other(c); read(c); });
            break;
        case "after a pass", "after a pass, chained":
            auto target = Target.make(t);
            auto paint = t.words(Target.width * Target.width, MemoryType.cpuVisible);
            t.hostWrites(paint.range);
            paint.cpu[] = 7;
            run(false, (c) {
                initializeTexture(c, target.texture);
                barrier(c, T, Access.transferWrite, Stage.colorOutput, Access.colorWrite);
                target.pass(c, {
                    bindPso(c, t.programs.paint);
                    draw(c, t.root(CorpusRoot(source: paint.pointer, mode: 1, width: Target.width),
                        touch(paint.range, Stage.none, Access.shaderRead)), DrawDesc(3));
                });
                if (twin == "after a pass, chained")
                    barrier(c, Stage.fragment, none, compute, none);
                write(t, c, at.x, seed);
                barrier(c, compute, Access.shaderWrite, compute, Access.shaderRead);
                read(c);
            });
            break;
        case "to the host":
            run(false, (c) {
                write(t, c, at.y, seed);
                barrier(c, compute, Access.shaderWrite, T, none);
                barrier(c, T, none, Stage.host, Access.hostRead);
            });
            break;
        case "to the host and on":
            auto copied = t.words(count), again = t.words(count, MemoryType.readback),
                source = t.words(count, MemoryType.cpuVisible);
            t.hostWrites(source.range);
            foreach (i, ref word; source.cpu)
                word = valueOf(seed + 1, i);
            run(false, (c) {
                write(t, c, at.y, seed);
                barrier(c, compute, Access.shaderWrite, T, none);
                copyMemory(c, copied.range, source.range);
                barrier(c, T, Access.transferWrite, Stage.host | compute, Access.hostRead | Access.shaderRead);
                copy(t, c, again, copied);
                copy(t, c, at.x, at.y);
                toHost(c);
            });
            t.finish();
            t.expect(again, i => valueOf(seed + 1, i));
            break;
        default:
            assert(0, twin);
        }
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("chained"), Twin("merged"), Twin("broken", race), Twin("two buffers"), Twin("two buffers, split"),
        Twin("another first"), Twin("another first, split"), Twin("another last"), Twin("another last, split"),
        Twin("after a pass"), Twin("after a pass, chained"), Twin("to the host"), Twin("to the host and on")]),

    // Oracle 25's passes (RHS2): what a pass does to its attachment is ordered
    // within it, and by RHS1 against all the rest.
    Trace("passes", (ref t, twin) {
        enum T = Stage.transfer, O = Stage.colorOutput;
        enum tw = Access.transferWrite, r = Access.colorRead, w = Access.colorWrite;
        auto at = Places.of(t);
        const seed = t.seed | 0xff00_0000;
        auto upload = t.words(count, MemoryType.cpuVisible);
        upload.cpu[] = seed;
        auto target = Target.make(t);
        const bool loads = twin == "load" || twin == "load, read alone" || twin == "load, write alone";
        const bool stores = twin == "a storage write" || twin == "two storage writes";
        const bool segments = twin == "segments";
        CommandBuffer*[] buffers;
        auto c = t.begin();
        initializeTexture(c, target.texture);
        barrier(c, T, tw, T, tw);
        copyMemoryToTexture(c, target.texture, Target.region, upload.range);
        barrier(c, T, tw, O, twin == "load" ? r | w : twin == "load, read alone" ? r : w);
        void mark()
        {
            bindPso(c, t.programs.markVertices);
            draw(c, t.root(CorpusRoot(destination: at.x.pointer, seed: seed),
                touch(at.x[0 .. 3].range, Stage.none, Access.shaderWrite)), DrawDesc(3));
        }

        target.pass(c, {
            if (stores)
                mark();
            if (twin == "two storage writes")
                mark();
        }, loads ? LoadOp.load : LoadOp.clear, suspends: segments);
        if (segments)
        {
            t.end(c);
            buffers ~= c;
            c = t.begin(empty: true);
            target.pass(c, {}, LoadOp.clear, resumes: true);
        }
        if (twin != "no barrier after")
            barrier(c, O, w, T, Access.transferRead);
        copyTextureToMemory(c, at.y.range, target.texture, Target.region);
        barrier(c, T, tw, Stage.host, Access.hostRead);
        t.end(c);
        t.submit(buffers ~ c);
        t.finish();
        t.expect(at.y, i => loads ? seed : 0xff00_0000);
    // Without the one the store, and without the other the load, sees neither the
    // initialization nor the copy.
    }, [Twin("load"), Twin("load, read alone", Findings(hazards: 2)),
        Twin("load, write alone", Findings(hazards: 2)), Twin("clear"), Twin("segments"), Twin("a storage write"),
        Twin("two storage writes", race),
        // The read sees neither those nor the clear and the store.
        Twin("no barrier after", Findings(hazards: 4))]),

    // And its subresources: a mip level of an array layer, all of its depths one
    // (RHI-D253).
    Trace("subresources", (ref t, twin) {
        enum T = Stage.transfer, O = Stage.colorOutput, tw = Access.transferWrite, w = Access.colorWrite;
        enum uint width = 16;
        const bool layers = twin.startsWith("layers"), levels = twin.startsWith("levels");
        const bool copies = twin.canFind("copies"), ordered = twin.endsWith("barrier");
        TextureDesc desc = { type: layers ? TextureType.twoDArray : TextureType.threeD,
            extent: Uint32x3(width, width, layers ? 1 : 2), slices: layers ? 2 : 1, mipLevels: 2,
            usage: TextureUsage.colorAttachment | TextureUsage.transferSource | TextureUsage.transferDestination };
        auto texture = t.texture(desc, t.textureHeap(getTextureSizeAlign(t.k.device, desc).size));
        // The second is of level 1, of layer 1 or of depth 1 of the same level.
        TextureRegion[2] regions = [whole(width, width),
            levels ? whole(width / 2, width / 2, 1) : whole(width, width, 0, layers)];
        regions[1].offset.z = !levels && !layers;
        RenderView*[2] views = [t.view(texture), t.view(texture, levels ? RenderViewDesc(1, 0) : RenderViewDesc(0, 1))];
        const uint[2] texels = [width * width, levels ? width * width / 4 : width * width];
        auto read = t.words(2 * width * width, MemoryType.readback);
        auto upload = t.words(2 * width * width, MemoryType.cpuVisible);
        upload.cpu[0 .. $ / 2] = 0xff00_0000;
        upload.cpu[$ / 2 .. $] = 0xffff_ffff;
        t.submit((c) {
            initializeTexture(c, texture);
            barrier(c, T, tw, T | O, tw | w);
            foreach (i; 0 .. 2)
            {
                if (i && ordered)
                    barrier(c, T | O, tw | w, T | O, tw | w);
                if (copies)
                {
                    copyMemoryToTexture(c, texture, regions[i], upload[i * $ / 2 .. i * $ / 2 + texels[i]].range);
                    continue;
                }
                const ColorAttachment[1] colors = [{ view: views[i], load: LoadOp.clear, clear: [i, i, i, 1] }];
                beginRenderPass(c, RenderPassDesc(colors: colors[]));
                endRenderPass(c);
            }
            barrier(c, T | O, tw | w, T, Access.transferRead);
            foreach (i; 0 .. 2)
                copyTextureToMemory(c, read[i * $ / 2 .. i * $ / 2 + texels[i]].range, texture, regions[i]);
            barrier(c, T, tw, Stage.host, Access.hostRead);
        });
        t.finish();
        foreach (i; 0 .. 2)
            t.expect(read[i * $ / 2 .. i * $ / 2 + texels[i]], _ => i ? 0xffff_ffff : 0xff00_0000);
    }, [Twin("depths", Findings(hazards: 4)), Twin("depths, barrier"), Twin("depths, copies", race),
        Twin("depths, copies, barrier"), Twin("levels"), Twin("levels, copies"), Twin("layers"),
        Twin("layers, copies")]),

    // An old texture is read late on another queue, and a new one initialized
    // over part of its bytes.
    Trace("L2", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed | 0xff00_0000;
        TextureDesc desc = { extent: Uint32x3(64, 64, 1), usage: TextureUsage.sampled
            | TextureUsage.transferSource | TextureUsage.transferDestination };
        const needs = getTextureSizeAlign(t.k.device, desc);
        auto heap = t.textureHeap(3 * needs.size + needs.alignment);
        auto elsewhere = twin == "other heap" ? t.textureHeap(needs.size) : heap;
        auto old = t.texture(desc, heap);
        auto upload = t.words(64 * 64, MemoryType.cpuVisible);
        upload.cpu[] = seed;
        const filled = t.submit((c) {
            initializeTexture(c, old);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            copyMemoryToTexture(c, old, whole(64, 64), upload.range);
        }, 0);
        t.writeSlot(0, old);
        const read = t.submit((c) {
            bindPso(c, t.programs.sample);
            dispatch(c, t.root(CorpusRoot(destination: at.y.pointer, width: 64, work: 2000, slot: 0),
                t.sampled(0) ~ touch(at.y.range, Stage.none, Access.shaderWrite)), Uint32x3(1, 64, 1));
            toHost(c);
        }, 1, [filled]);
        // Over its first bytes, its later ones, or none of them.
        const ulong offset = twin == "other heap" || twin == "start" || twin == "start, no wait" ? 0
            : twin == "beside" ? (needs.size + needs.alignment - 1) / needs.alignment * needs.alignment
            : needs.size > needs.alignment ? needs.alignment : 0;
        if (twin == "middle, seen, no wait")
            t.wait(read);
        auto fresh = t.texture(desc, elsewhere, offset);
        const bool waits = twin == "start" || twin == "middle" || twin == "middle, seen";
        if (twin == "middle, seen")
            t.wait(read);
        t.submit((c) { initializeTexture(c, fresh); }, 0, waits ? [read] : null);
        t.finish();
        t.expect(at.y, i => seed);
    }, [Twin("start"), Twin("middle"), Twin("middle, seen"), Twin("beside"), Twin("other heap"),
        // The fill and the read both come before it, unordered.
        Twin("start, no wait", Findings(hazards: 2)), Twin("middle, no wait", Findings(hazards: 2)),
        Twin("middle, seen, no wait", Findings(hazards: 2))], Queues(compute: 1)),

    // The bytes of X go to another use on another queue, once the host has seen
    // its writer done.
    Trace("L3.reuse", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        const bool sameQueue = twin == "barrier" || twin == "no barrier";
        const w1 = t.submit((c) { write(t, c, at.x, seed + 1); }, 0);
        t.wait(w1);
        t.hostWrites(at.x.range);
        const later = twin == "later point" ? t.submit((CommandBuffer*[]).init, 0) : w1;
        t.submit((c) {
            if (twin == "barrier")
                barrier(c, compute, Access.shaderWrite, compute, Access.shaderWrite);
            write(t, c, at.x, seed, 0);
            barrier(c, compute, Access.shaderWrite, compute, Access.shaderRead);
            copy(t, c, at.y, at.x);
            toHost(c);
        }, !sameQueue, twin == "waits" || twin == "later point" ? [later] : null);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    // On another queue both the new write and the read after it race; on its own
    // the later barrier orders the read.
    }, [Twin("waits"), Twin("later point"), Twin("barrier"), Twin("no wait", Findings(hazards: 2)),
        Twin("no barrier", race)], Queues(compute: 1)),

    // The host overwrites X once it has seen its writer done; a reader on
    // another queue still waits for that writer.
    Trace("L3.overwritten", (ref t, twin) {
        auto at = Places.of(t);
        const seed = t.seed;
        auto x = t.words(count, MemoryType.cpuVisible);
        const w1 = t.submit((c) { write(t, c, x, seed + 1); }, 0);
        t.wait(w1);
        t.hostWrites(x.range);
        foreach (i, ref word; x.cpu)
            word = valueOf(seed, i);
        t.submit((c) { copy(t, c, at.y, x); toHost(c); }, 1, twin == "waits" ? [w1] : null);
        t.finish();
        t.expect(at.y, i => valueOf(seed, i));
    }, [Twin("waits"), Twin("no wait", race)], Queues(compute: 1)),

    // A slot that names A is rewritten to name B before the submission, and A
    // destroyed (RHD8).
    Trace("L3.slot", (ref t, twin) {
        auto at = Places.of(t);
        TextureDesc desc = { extent: Uint32x3(64, 64, 1), usage: TextureUsage.sampled
            | TextureUsage.transferDestination };
        const needs = getTextureSizeAlign(t.k.device, desc);
        const ulong next = (needs.size + needs.alignment - 1) / needs.alignment * needs.alignment;
        auto heap = t.textureHeap(next + needs.size);
        auto a = t.texture(desc, heap), b = t.texture(desc, heap, next);
        auto upload = t.words(2 * 64 * 64, MemoryType.cpuVisible);
        upload.cpu[0 .. 64 * 64] = 0xff00_0001;
        upload.cpu[64 * 64 .. $] = 0xff00_0002;
        t.submit((c) {
            initializeTexture(c, a);
            initializeTexture(c, b);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            copyMemoryToTexture(c, a, whole(64, 64), upload[0 .. 64 * 64].range);
            copyMemoryToTexture(c, b, whole(64, 64), upload[64 * 64 .. 2 * 64 * 64].range);
            barrier(c, Stage.transfer, Access.transferWrite, compute, Access.shaderRead);
        });
        t.finish();
        t.writeSlot(0, a);
        auto reader = t.begin();
        bindPso(reader, t.programs.sample);
        // The slot is read when the work runs, which is after the rewrite.
        const root = t.root(CorpusRoot(destination: at.y.pointer, width: 64, slot: 0));
        dispatch(reader, root, Uint32x3(1, 64, 1));
        toHost(reader);
        t.writeSlot(0, b);
        t.declare(root, t.sampled(0) ~ touch(at.y.range, Stage.none, Access.shaderWrite));
        t.drop(a);
        t.end(reader);
        t.submit([reader]);
        t.finish();
        t.expect(at.y, i => 0xff00_0002);
    }, [Twin("rewritten")]),
];

/// A target for the passes of a trace, made anew each time.
struct Target
{
    enum uint width = 64;
    enum TextureRegion region = whole(width, width);
    Texture* texture;
    RenderView* view;

    static Target make(ref Track t)
    {
        TextureDesc desc = { extent: Uint32x3(width, width, 1),
            usage: TextureUsage.colorAttachment | TextureUsage.transferSource | TextureUsage.transferDestination };
        auto texture = t.texture(desc, t.textureHeap(getTextureSizeAlign(t.k.device, desc).size));
        return Target(texture, t.view(texture));
    }

    /// Clears it, or loads it, and draws.
    void pass(CommandBuffer* c, scope void delegate() draws, LoadOp load = LoadOp.clear, bool resumes = false,
        bool suspends = false) const
    {
        ColorAttachment[1] colors = [ColorAttachment(cast(RenderView*) view, load)];
        RenderPassDesc desc = { colors: colors[], resumes: resumes, suspends: suspends };
        beginRenderPass(c, desc);
        draws();
        endRenderPass(c);
    }
}

// ---------------------------------------------------------------------------
// S5's illegal twins

/// An operation of an invocation on a word.
struct Operation
{
    uint word;
    bool writes;
    bool atomic;
}

/// Whether two invocations that run these may race: RHP12's atomics order
/// nothing but themselves, so a pair on one word of which one writes needs both
/// to be atomic.
bool mayRace(const(Operation)[] first, const(Operation)[] second) @safe pure nothrow @nogc
{
    foreach (a; first)
        foreach (b; second)
            if (a.word == b.word && (a.writes || b.writes) && !(a.atomic && b.atomic))
                return true;
    return false;
}

/// Atomic additions are legal; plain or mixed ones, and a payload behind a
/// relaxed flag, are not. Only the first is compiled (S5).
@("rhi.vulkan.traces.S5.illegal")
@safe pure nothrow @nogc unittest
{
    import std.array : staticArray;

    enum counter = 0, flag = 1, payload = 2;
    const atomic = [Operation(counter, true, true)].staticArray;
    const plain = [Operation(counter, false, false), Operation(counter, true, false)].staticArray;
    assert(!mayRace(atomic, atomic));
    assert(mayRace(plain, plain) && mayRace(atomic, plain));
    const publish = [Operation(payload, true, false), Operation(flag, true, true)].staticArray;
    const consume = [Operation(flag, false, true), Operation(payload, false, false)].staticArray;
    assert(mayRace(publish, consume));
}

// ---------------------------------------------------------------------------
// Oracle 25: barriers that name what the queue or the device lacks

/// A write, two barriers through `between`, and a read. What the library records
/// and what it lowers say the same, and both as the oracle has it (RHI-D74,
/// RHI-D78).
@("rhi.vulkan.traces.offered")
@system unittest
{
    static struct Case
    {
        string name;
        Gpu gpu;
        Reach reach;
        Queues queues;
        uint queue;
        string[] hidden;
        Stage between; /// Of the first barrier's second side.
        Stage fromAgain; /// Of the second one's first side.
        size_t hazards;
    }

    enum C = Stage.compute, T = Stage.transfer, F = Stage.fragment, M = Stage.mesh;
    enum one = Queues(compute: 1);
    static immutable Case[] cases = [
        // `mesh` on a device without it.
        Case("no mesh", Gpu.lavapipe, Reach.captured, Queues.init, 0, ["meshShader"], M | T, M | C, 1),
        Case("no mesh, chained", Gpu.lavapipe, Reach.captured, Queues.init, 0, ["meshShader"], M | T, M | C | T, 0),
        Case("no mesh, natively", Gpu.lavapipe, Reach.recorded, Queues.init, 0, ["meshShader"], M | T, M | C | T, 0),
        // `fragment` on a compute-only queue.
        Case("compute-only", Gpu.lavapipe, Reach.captured, one, 1, null, F | T, F, 1),
        Case("compute-only, chained", Gpu.lavapipe, Reach.captured, one, 1, null, F | T, F | T, 0),
        Case("compute-only, natively", Gpu.discrete, Reach.recorded, one, 1, null, F | T, F | T, 0),
    ];
    foreach (ref each; cases)
    {
        if (each.gpu != Gpu.lavapipe && !present(each.gpu))
            continue;
        auto t = Track.make(each.gpu, each.reach, each.queues, each.hidden.dup);
        auto x = t.words(64), y = t.words(64, MemoryType.readback);
        t.submit((c) {
            write(t, c, x, 1);
            barrier(c, C, Access.shaderWrite, each.between, Access.none);
            barrier(c, each.fromAgain, Access.none, C, Access.shaderRead);
            copy(t, c, y, x);
        }, each.queue);
        assert(t.verdict == Findings(hazards: each.hazards), text(each.name, ": ", t.verdict));
        // The same from the native barriers.
        t.steps[$ - 1].job.commands = relowered(t, t.steps[$ - 1].job.commands);
        assert(t.verdict == Findings(hazards: each.hazards), text(each.name, ", lowered: ", t.verdict));
    }
}

/// A barrier is judged as it is given, on each queue, and not by what the queue
/// leaves of it: two of these have the same effective access kinds, none, and one
/// of the two is an error (oracle 23, S1; RHI-D261).
@("rhi.vulkan.traces.barriersAsGiven")
@system unittest
{
    static struct Case
    {
        Stage after;
        Access access;
        bool faulty;
    }

    auto t = Track.make(Gpu.lavapipe, Reach.captured, Queues(1, 1));
    with (Stage) with (Access)
        foreach (each; [Case(transfer, shaderRead, true), Case(transfer, Access.none), Case(fragment, shaderRead),
                Case(host, hostRead), Case(allCommands, hostRead, true)])
            foreach (queue; 0 .. 3)
            {
                t.steps = null;
                t.submit((c) => barrier(c, Stage.compute, shaderWrite, each.after, each.access), queue);
                assert(t.verdict == Findings(barriers: each.faulty), text(each, " on queue ", queue));
                t.finish();
            }
}

/// Whether the machine has this GPU, for a test that does more than its part.
bool present(Gpu gpu)
{
    auto sink = new Sink;
    DeviceDesc desc = { adapter: gpu, diagnostics: sink.diagnostics };
    const made = create(desc);
    if (made.error == GpuError.none)
        destroyDevice(cast(Device*) made.device);
    return made.error == GpuError.none;
}

/// `commands` with each barrier as the driver was given it, in the contract's
/// words; one the library left out is gone.
Command[] relowered(ref Track t, const(Command)[] commands)
{
    auto native = t.k.f.hooks.commands.all.filter!(c => c.kind == NativeCommand.Kind.barrier)
        .map!(c => contractOf(c)).array;
    Command[] found;
    foreach (ref command; commands)
        if (!command.isBarrier)
            found ~= command;
        else if (native.length)
        {
            found ~= native[0];
            native = native[1 .. $];
        }
    assert(native.length == 0);
    return found;
}

/// On a copy-only queue a copy, a barrier that names `fragment` too, and a copy
/// of the result; and what each queue leaves of a barrier to `fragment`, as the
/// driver is given it (RHC10, RHB8).
@("rhi.vulkan.traces.offered.masks")
@system unittest
{
    enum T = Stage.transfer, F = Stage.fragment;
    foreach (chained; [true, false])
    {
        auto t = Track.make(Gpu.lavapipe, Reach.captured, Queues(copy: 1));
        auto a = t.words(64), x = t.words(64), y = t.words(64);
        t.submit((c) {
            copyMemory(c, x.range, a.range);
            barrier(c, T, Access.transferWrite, chained ? F | T : F, chained ? Access.transferRead : Access.none);
            copyMemory(c, y.range, x.range);
        }, 1);
        assert(t.verdict == Findings(hazards: !chained), text(t.verdict));
    }

    foreach (reach; [Reach.captured, Reach.recorded])
    {
        const gpu = reach == Reach.captured ? Gpu.lavapipe : Gpu.discrete;
        if (!present(gpu))
            continue;
        auto t = Track.make(gpu, reach, Queues(compute: 1));
        t.submit((c) {
            barrier(c, compute, Access.shaderWrite, F, Access.shaderRead); // nothing is left
            barrier(c, compute, Access.shaderWrite, F | T, Access.shaderRead | Access.transferRead);
        }, 1);
        const given = t.k.f.hooks.commands.all.filter!(c => c.kind == NativeCommand.Kind.barrier)
            .map!(c => contractOf(c)).array;
        assert(given == [order(compute, Access.shaderWrite, T, Access.transferRead)], text(given));
    }
}
