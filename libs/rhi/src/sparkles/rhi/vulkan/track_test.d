/**
Runs a trace or a scenario of the hazard corpus through the library, and writes
down what it did for `sparkles.rhi.trace_test` to judge
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 4 and 23).

A track is native, where the driver runs the work and the host reads what it
left, or captured, where the hooks of RHQ9 stand in the driver's place: the
library records, checks and submits as ever, and no native call is made. A
program that races is only ever captured (RHI-D127). So is one for a queue the
device does not have. What a native track does is judged before it is done: one
that was meant to be correct and is not fails without a race on the driver.
*/
module sparkles.rhi.vulkan.track_test;

version (unittest):

import std.conv : text;

import sparkles.rhi;
import sparkles.rhi.hazard_test : Command, commandsOf, Job, order, Point, touch;
import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.stages : offeredStages, QueueKind;
import sparkles.rhi.trace_test : Findings, judge, Judge, Step;
import sparkles.rhi.vulkan.commands : recordsOf;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.hooks : NativeCommand, semaphoreOf, TestHooks;
import sparkles.rhi.vulkan.kit_test : Kit;
import sparkles.rhi.vulkan.shaders_test : binary, CorpusRoot;
import sparkles.rhi.vulkan.state : st;
import sparkles.test_runner.skip : skipTest;

package(sparkles.rhi):

/// Words the host and the shaders share.
struct Words
{
    GpuRange range;
    uint[] cpu; /// Empty in memory the host does not map.

    GpuPointer!uint pointer() const => GpuPointer!uint(range.address);

    Words opSlice(size_t from, size_t to) => Words(GpuRange(range.address + from * 4, (to - from) * 4),
        cpu is null ? null : cpu[from .. to]);

    uint count() const => cast(uint)(range.size / 4);
}

/// The corpus's shaders.
struct Programs
{
    Pso* fill, copy, mark, sample, take; /// Of compute.
    Pso* markVertices, paint; /// Of rasters into `rgba8Unorm`.
}

/// The queues of a track besides queue 0, the general one, in their order.
struct Queues
{
    uint compute;
    uint copy;
}

/// How far a track's work goes.
enum Reach : ubyte
{
    native, /// The driver runs it.
    recorded, /// The driver records it, so that the layers see it, and is given no submission.
    captured, /// The driver is not called.
}

/// ditto
struct Track
{
    Kit k;
    bool captured; /// Whether the driver runs nothing.
    Step[] steps; /// What was done.
    Stage[uint] offered; /// Of each queue.
    Programs programs;
    ulong[5] last; /// The last value submitted, by timeline.
    private ulong[5] seen; // the last the host saw reached
    uint seed = 0x1000; /// Of the iteration: none repeats.

    private bool native; // the driver runs the work
    private Judge ahead; // of what a native track did and is about to do
    private Timeline*[5] timelines; // one for each queue, and another of queue 0's
    private CommandPool*[4] pools;
    private uint queues;
    private GpuHeap roots;
    private size_t rootsUsed;
    private GpuHeap[] heaps;
    private TextureHeap[] textureHeaps;
    private Command[][ulong] declared; // by root: what its shaders reach
    private Stage[Pso*] stagesOf;
    private Command[][CommandBuffer*] recorded;
    private Command[Texture*] textures; // each one's bytes and number
    private Texture*[RenderView*] viewed;
    private TextureDescriptorHeap* slots;
    private Texture*[8] slotted;
    private uint textureCount;

    @disable this(this);

    /// On queue 0 and the others.
    static Track make(Gpu gpu, Reach reach, Queues others = Queues.init, string[] hidden = null,
        string file = __FILE__, size_t line = __LINE__)
    {
        auto hooks = new TestHooks;
        hooks.recordAccesses = true;
        hooks.hidden = hidden;
        hooks.captureSubmits = reach != Reach.native;
        hooks.captureRecording = reach == Reach.captured;
        hooks.commands.items = new NativeCommand[reach == Reach.native ? 0 : 1024];
        if (reach == Reach.captured)
            hooks.pretendQueues = [0, gpu == Gpu.discrete ? 0 : others.compute, others.copy];
        auto t = Track(Kit.make(gpu, hooks, DeviceDesc(computeQueues: others.compute), 0, CommandPoolDesc.init, file,
            line), reach != Reach.native);
        t.native = reach == Reach.native;
        const caps = t.k.f.caps.queues;
        t.queues = 1 + others.compute + others.copy;
        if (caps.length < t.queues)
            skipTest(text("needs ", t.queues, " queues, and ", gpu, " has ", caps.length));
        foreach (q; 0 .. t.queues)
        {
            t.timelines[q] = createTimeline(t.k.device, q);
            t.pools[q] = createCommandPool(t.k.device, CommandPoolDesc(queue: q));
            assert(t.timelines[q] && t.pools[q]);
            t.offered[q] = offeredStages(caps[q].kind, t.k.f.caps.meshShading);
        }
        t.ahead.model.offered = t.offered;
        t.timelines[t.queues] = createTimeline(t.k.device);
        t.roots = createGpuHeap(t.k.device, 64 * 1024);
        t.heaps ~= t.roots;
        t.slots = createTextureDescriptorHeap(t.k.device, t.slotted.length);
        assert(t.slots);
        Pso* compute(string name)(string entry)
            => t.k.pso(ComputePsoDesc(ShaderStage(binary!(name ~ ".comp"), entry, Uint32x3(64, 1, 1))));
        Pso* raster(string name)(string entry)
            => t.k.pso(RasterPsoDesc(vertex: ShaderStage(binary!(name ~ ".vert"), entry),
                fragment: ShaderStage(binary!"corpus_color.frag", "colorFragment"),
                colorTargets: [ColorTargetDesc(Format.rgba8Unorm)]));
        with (t.programs)
        {
            fill = compute!"corpus_fill"("fillMain");
            copy = compute!"corpus_copy"("copyMain");
            mark = compute!"corpus_mark"("markMain");
            sample = compute!"corpus_sample"("sampleMain");
            take = compute!"corpus_take"("takeMain");
            markVertices = raster!"corpus_mark"("markVertex");
            paint = raster!"corpus_full"("fullVertex");
            foreach (pso; [fill, copy, mark, sample, take])
                t.stagesOf[pso] = Stage.compute;
            t.stagesOf[markVertices] = Stage.vertex;
            t.stagesOf[paint] = Stage.fragment;
        }
        return t;
    }

    ~this()
    {
        if (k.f.device is null)
            return;
        if (captured)
            foreach (i, value; last)
                if (value)
                    k.f.hooks.reach(timelines[i], value);
        cast(void) waitIdle(k.device);
        destroyTextureDescriptorHeap(slots);
        foreach (view; viewed.byKey)
            destroyRenderView(cast(RenderView*) view);
        foreach (texture; textures.byKey)
            destroyTexture(cast(Texture*) texture);
        foreach (heap; textureHeaps)
            destroyTextureHeap(heap);
        foreach (heap; heaps)
            destroyGpuHeap(heap);
        foreach (pool; pools)
            destroyCommandPool(pool);
        foreach (timeline; timelines)
            destroyTimeline(timeline);
    }

    /// The number of queue 0's second timeline.
    uint other() const => queues;

    /// Writes down what is about to be done, or an observation made. A native
    /// track ends here if the contract forbids it.
    private void note(Step step)
    {
        steps ~= step;
        if (!native)
            return;
        ahead.take(step);
        assert(ahead.found.clean, text("not done, since it races: ", ahead.found, ", ", step));
    }

    // --- Memory ---------------------------------------------------------------

    /// Words in a heap of their own.
    Words words(size_t count, MemoryType type = MemoryType.gpuOnly)
    {
        auto heap = createGpuHeap(k.device, count * 4, type);
        assert(heap, k.f.sink.last.idup);
        heaps ~= heap;
        return Words(heap.range, heap.cpu is null ? null : cast(uint[]) heap.cpu[0 .. count * 4]);
    }

    /// Room for textures.
    TextureHeap textureHeap(ulong size)
    {
        auto heap = createTextureHeap(k.device, size);
        assert(heap, k.f.sink.last.idup);
        textureHeaps ~= heap;
        return heap;
    }

    /// A texture at `offset` of `heap`, not yet initialized.
    Texture* texture(TextureDesc desc, TextureHeap heap, ulong offset = 0)
    {
        auto made = createTexture(k.device, desc, heap, offset);
        assert(made, k.f.sink.last.idup);
        ulong number;
        while (textureHeaps[number].owner !is heap.owner)
            ++number;
        // The model knows bytes by address, and a texture's have none: they get
        // one that no memory has.
        const bytes = GpuRange((number + 1) << 56 | offset, getTextureSizeAlign(k.device, desc).size);
        textures[made] = Command(range: bytes, texture: ++textureCount);
        return made;
    }

    /// A view of all of it.
    RenderView* view(Texture* texture)
    {
        auto made = createRenderView(texture);
        assert(made, k.f.sink.last.idup);
        viewed[made] = texture;
        return made;
    }

    /// Destroys it, its views first. The host gives its bytes to another use.
    void drop(Texture* texture)
    {
        note(Step(Step.Kind.hostWrite, Job.init, Point.init, textures[texture].range));
        foreach (v; viewed.keys)
            if (viewed[v] is texture)
            {
                destroyRenderView(cast(RenderView*) v);
                viewed.remove(v);
            }
        destroyTexture(cast(Texture*) texture);
        textures.remove(texture);
    }

    // --- What a shader reaches ------------------------------------------------

    /// An access of the texture's bytes.
    Command of(Texture* texture, Stage stage, Access access)
    {
        auto command = textures[texture];
        command.stage = stage;
        command.access = access;
        return command;
    }

    /// Where the model finds a slot of the track's descriptor heap.
    private static GpuRange bytesOf(uint slot) => GpuRange(0x80UL << 56 | slot * 64, 64);

    /// The host writes a slot.
    void writeSlot(uint slot, Texture* texture)
    {
        hostWrites(bytesOf(slot));
        const error = writeTextureDescriptor(slots, slot, texture);
        assert(error == GpuError.none, k.f.sink.last.idup);
        slotted[slot] = texture;
    }

    /// What a shader reaches that samples what the slot holds now.
    Command[] sampled(uint slot)
        => [touch(bytesOf(slot), Stage.none, Access.descriptorRead), of(slotted[slot], Stage.none, Access.shaderRead)];

    /// Writes a root, and says what the shaders that are given it will reach.
    ulong root(CorpusRoot value, Command[] reaches...)
    {
        const range = roots.range(rootsUsed, 64);
        hostWrites(range);
        *cast(CorpusRoot*) &roots.cpu[rootsUsed] = value;
        rootsUsed += 64;
        declare(range.address, reaches ~ touch(range, Stage.none, Access.shaderRead));
        return range.address;
    }

    /// ditto: of a root that something else writes
    void declare(ulong address, Command[] reaches)
    {
        declared[address] = reaches.dup;
    }

    // --- Recording and submitting ---------------------------------------------

    CommandBuffer* begin(uint queue = 0)
    {
        auto c = beginCommands(pools[queue]);
        assert(c !is null);
        setTextureDescriptorHeap(c, slots);
        return c;
    }

    /// Ends a buffer and keeps what it holds.
    void end(CommandBuffer* c)
    {
        const error = endCommands(c);
        assert(error == GpuError.none, k.f.sink.last.idup);
        Command[] commands;
        Stage bound;
        foreach (ref record; recordsOf(c))
            commands ~= accessesOf(record, bound);
        recorded[c] = commands;
    }

    private Command[] accessesOf(ref const CommandRecord r, ref Stage bound)
    {
        Command[] of(const Texture* texture, Stage stage, Access access)
            => [this.of(cast(Texture*) texture, stage, access)];

        Command memory(GpuRange range, Access access) => touch(range, Stage.transfer, access);
        // What a shader reaches, each by the stage named, or by every one bound.
        Command[] shaders()
        {
            Command[] all;
            foreach (reach; declared.get(r.root, null))
            {
                if (reach.stage == Stage.none)
                    reach.stage = bound;
                all ~= reach;
            }
            return all;
        }

        final switch (r.kind) with (CommandKind)
        {
        case barrier, copyMemory:
            return commandsOf(r);
        case initializeTexture:
            auto made = of(r.destinationTexture, Stage.transfer, Access.transferWrite);
            made[0].initializes = true;
            return made;
        case copyMemoryToTexture:
            return memory(r.source, Access.transferRead)
                ~ of(r.destinationTexture, Stage.transfer, Access.transferWrite);
        case copyTextureToMemory:
            return of(r.sourceTexture, Stage.transfer, Access.transferRead)
                ~ memory(r.destination, Access.transferWrite);
        case copyTexture, blitTexture:
            return of(r.sourceTexture, Stage.transfer, Access.transferRead)
                ~ of(r.destinationTexture, Stage.transfer, Access.transferWrite);
        case beginRenderPass:
            Command[] all;
            foreach (ref color; r.pass.colors[0 .. r.pass.colorCount])
                all ~= of(viewed[cast(RenderView*) color.view], Stage.colorOutput,
                    color.load == LoadOp.load ? Access.colorRead | Access.colorWrite : Access.colorWrite);
            assert(r.pass.depthStencil.view is null, "no trace uses depth");
            return all;
        case bindPso:
            bound = stagesOf[cast(Pso*) r.pso];
            return null;
        case drawIndexed:
            return touch(r.indices, Stage.indexInput, Access.indexRead) ~ shaders();
        case drawIndirect, dispatchIndirect:
            return touch(r.arguments.arguments, Stage.indirect, Access.indirectRead) ~ shaders();
        case drawIndexedIndirect:
            return [touch(r.indices, Stage.indexInput, Access.indexRead),
                touch(r.arguments.arguments, Stage.indirect, Access.indirectRead)] ~ shaders();
        case draw, dispatch:
            return shaders();
        case drawMesh:
            assert(0, "no trace uses meshes");
        case setTextureDescriptorHeap, setSamplerDescriptorHeap, endRenderPass, setViewport, setScissor,
                setDepthStencil, setBlendConstants, writeTimestamp:
            return null;
        }
    }

    /// Submits buffers that were ended, and gives the point, of the queue's
    /// timeline or of `timeline`.
    TimelinePoint submit(CommandBuffer*[] buffers, uint queue = 0, const(TimelinePoint)[] waits = null,
        uint timeline = uint.max)
    {
        import sparkles.rhi : submit;

        const t = timeline == uint.max ? queue : timeline;
        auto point = TimelinePoint(timelines[t], last[t] + 1);
        SubmitDesc desc = { commandBuffers: buffers, waits: waits, completion: point };
        auto hooks = k.f.hooks;
        hooks.submitCount = 0;
        // Written down first: the model takes submissions in the order they
        // enter their queues, and another thread may submit next.
        Job job = { queue: queue, completion: pointOf(point) };
        foreach (wait; waits)
            job.waits ~= pointOf(wait);
        foreach (buffer; buffers)
            job.commands ~= recorded[buffer];
        note(Step(Step.Kind.submit, job));
        ++last[t];
        const error = submit(k.device, desc, queue);
        assert(error == GpuError.none, k.f.sink.last.idup);
        if (captured)
        {
            // What the driver would have been given says the same.
            const taken = hooks.submits[0];
            assert(hooks.submitCount == 1 && taken.queue is st(k.device).queues[queue].handle);
            assert(taken.bufferCount == buffers.length && taken.waitCount == waits.length && taken.signalCount == 1);
            foreach (i, buffer; buffers)
                assert(taken.buffers[i] is st(buffer).handle);
            foreach (i, wait; waits)
                assert(taken.waits[i].semaphore is semaphoreOf(cast(Timeline*) wait.timeline)
                    && taken.waits[i].value == wait.value);
            assert(taken.signals[0].semaphore is semaphoreOf(timelines[t])
                && taken.signals[0].value == point.value);
        }
        return point;
    }

    /// ditto: one buffer, recorded by `record`
    TimelinePoint submit(scope void delegate(CommandBuffer*) record, uint queue = 0,
        const(TimelinePoint)[] waits = null)
    {
        auto c = begin(queue);
        record(c);
        end(c);
        return submit([c], queue, waits);
    }

    private Point pointOf(const TimelinePoint point) const
    {
        foreach (i, timeline; timelines)
            if (timeline is point.timeline)
                return Point(cast(uint) i, point.value);
        assert(0);
    }

    // --- The host -------------------------------------------------------------

    /// The host sees `point` reached.
    void wait(const TimelinePoint point)
    {
        if (captured)
            k.f.hooks.reach(cast(Timeline*) point.timeline, point.value);
        const error = waitTimeline(cast(TimelinePoint) point);
        assert(error == GpuError.none, k.f.sink.last.idup);
        const at = pointOf(point);
        seen[at.timeline] = at.value;
        note(Step(Step.Kind.observe, Job.init, at));
    }

    /// The host is about to write these bytes, or to give them another use.
    void hostWrites(GpuRange range)
    {
        note(Step(Step.Kind.hostWrite, Job.init, Point.init, range));
    }

    /// Reads `words`, which must be what `expected` says of each.
    void expect(Words words, scope uint delegate(size_t) expected, string file = __FILE__, size_t line = __LINE__)
    {
        import core.exception : AssertError;

        note(Step(Step.Kind.hostRead, Job.init, Point.init, words.range));
        if (captured)
            return;
        foreach (i, word; words.cpu)
            if (word != expected(i))
                throw new AssertError(text("word ", i, " is ", word, ", not ", expected(i)), file, line);
    }

    /// A point of a timeline.
    TimelinePoint at(uint timeline, ulong value) => TimelinePoint(timelines[timeline], value);

    /// Everything submitted is done: the pools and the roots start anew.
    void finish()
    {
        foreach (i, value; last)
            if (value > seen[i])
                wait(TimelinePoint(timelines[i], value));
        restart();
    }

    /// ditto, where the program has waited already
    void restart()
    {
        foreach (pool; pools[0 .. queues])
            assert(resetCommandPool(pool) == GpuError.none);
        rootsUsed = 0;
        recorded = null;
        seed += 2;
    }

    /// What the contract says of all of it.
    Findings verdict() => native ? ahead.found : judge(steps, offered);
}

/// A native track stops before the submission that would race, and before a read
/// the host may not make; a captured one goes on, and its verdict says so.
@("rhi.vulkan.track.judgesFirst")
@system unittest
{
    import core.exception : AssertError;
    import std.algorithm.searching : startsWith;

    static void twice(ref Track t, Words x, bool ordered)
    {
        t.submit((c) {
            foreach (i; 0 .. 2)
            {
                if (i && ordered)
                    barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
                copyMemory(c, x[0 .. 4].range, x[4 .. 8].range);
            }
        });
    }

    foreach (reach; [Reach.native, Reach.captured])
    {
        auto t = Track.make(Gpu.lavapipe, reach);
        auto x = t.words(8, MemoryType.readback);
        twice(t, x, ordered: true);
        assert(t.verdict.clean);
        const submitted = t.last[0];
        string said;
        try
            twice(t, x, ordered: false);
        catch (AssertError error)
            said = error.msg;
        if (reach == Reach.captured)
        {
            assert(said is null && t.verdict.hazards != 0);
            continue;
        }
        assert(said.startsWith("not done, since it races: "), said);
        // The library was never asked.
        assert(t.last[0] == submitted);
    }
}
