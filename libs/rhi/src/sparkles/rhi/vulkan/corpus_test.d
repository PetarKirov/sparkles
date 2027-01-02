/**
The hazard corpus ($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing),
oracle 4): eighteen producers and consumers, each ordered as the contract asks,
and with that order missing or too weak in twenty-five ways.

An iteration records, submits, waits, and compares what the consumer got with
what the producer wrote in this one. A correct variant runs on the driver, where
every result must be right, and is clean to the model; a broken one goes as far
as the hook before the native call and is judged by the model (RHI-D127). The
programs are P3's
($(LINK2 ../../../../../docs/research/rhi/experiments/p3-sync/README.md, its
prototype)), kept to the rules as they stand now: a barrier follows each
initialization (RHM8), an iteration waits for those before it, whatever the
host has seen (RHQ4, RHS5), and textures that share bytes are made anew each
time (RHM9).
*/
module sparkles.rhi.vulkan.corpus_test;

version (unittest):

import std.algorithm.searching : all, canFind, endsWith;
import std.algorithm.iteration : filter;
import std.conv : text;
import std.range : iota;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.hazard_test : Command, touch;
import sparkles.rhi.trace_test : Findings, needless, Step;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.kit_test : whole;
import sparkles.rhi.vulkan.shaders_test : CorpusRoot;
import sparkles.rhi.vulkan.track_test : Queues, Reach, Track, Words;
import sparkles.test_runner.attributes : slow;

private:

/// How much an iteration does.
struct Sizes
{
    uint words = 1 << 18; /// Of each buffer.
    uint work = 1000; /// How long a producer waits before its access.
    uint width = 1024; /// Of the square textures, a multiple of 64.
    uint paintWork = 100; /// As `work`, for a pixel.
}

/// P3's, which showed each broken variant on RADV.
enum Sizes large = { words: 1 << 20, work: 2000, width: 2048, paintWork: 200 };
/// For a GPU that shares the host's memory.
enum Sizes medium = { words: 1 << 16, work: 500, width: 512, paintWork: 50 };
/// For a driver that runs on the CPU.
enum Sizes small = { words: 1 << 14, work: 100, width: 64, paintWork: 20 };

/// What the scenarios share.
struct Ground
{
    Track t;
    Sizes sizes;
    bool twoQueues;
    Words x, arguments; /// Of the GPU alone.
    Words upload; /// The host writes it.
    Words y; /// Where each consumer writes, and the host reads.
    TextureDesc desc, tiny;
    TextureHeap heap; /// Three textures of `desc`, and the tiny one.
    TextureHeap shared_; /// The one two textures have by turns.
    Texture* target, red, green, speck;
    RenderView* targetView, speckView;
    private const(TimelinePoint)[] before; // the last points of the iteration before
    private bool[2] ordered; // the queues that wait for them already

    @disable this(this);

    static Ground make(Gpu gpu, Reach reach, Sizes sizes, bool twoQueues, string file = __FILE__,
        size_t line = __LINE__)
    {
        auto g = Ground(Track.make(gpu, reach, Queues(compute: twoQueues), null, file, line), sizes, twoQueues);
        const texels = sizes.width * sizes.width, most = texels > sizes.words ? texels : sizes.words;
        g.x = g.t.words(most);
        g.arguments = g.t.words(64);
        g.upload = g.t.words(most + texels, MemoryType.cpuVisible);
        g.y = g.t.words(most, MemoryType.readback);

        g.desc = TextureDesc(extent: Uint32x3(sizes.width, sizes.width, 1), usage: TextureUsage.colorAttachment
            | TextureUsage.sampled | TextureUsage.transferSource | TextureUsage.transferDestination);
        g.tiny = TextureDesc(extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment);
        const needs = getTextureSizeAlign(g.t.k.device, g.desc), last = getTextureSizeAlign(g.t.k.device, g.tiny);
        ulong up(ulong at) => (at + g.t.k.f.caps.textureHeapAlignment - 1) / g.t.k.f.caps.textureHeapAlignment
            * g.t.k.f.caps.textureHeapAlignment;
        const stride = up(needs.size);
        g.heap = g.t.textureHeap(3 * stride + last.size);
        g.shared_ = g.t.textureHeap(needs.size);
        g.target = g.t.texture(g.desc, g.heap);
        g.red = g.t.texture(g.desc, g.heap, stride);
        g.green = g.t.texture(g.desc, g.heap, 2 * stride);
        g.speck = g.t.texture(g.tiny, g.heap, 3 * stride);
        g.targetView = g.t.view(g.target);
        g.speckView = g.t.view(g.speck);
        g.t.writeSlot(0, g.target);

        g.submit((c) {
            foreach (texture; [g.target, g.red, g.green, g.speck])
                initializeTexture(c, texture);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            g.upload.cpu[0 .. texels] = reds;
            g.upload.cpu[texels .. 2 * texels] = greens;
            copyMemoryToTexture(c, g.red, g.region, g.upload[0 .. texels].range);
            copyMemoryToTexture(c, g.green, g.region, g.upload[texels .. 2 * texels].range);
        });
        g.finish();
        return g;
    }

    uint texels() const => sizes.width * sizes.width;

    TextureRegion region() const => whole(sizes.width, sizes.width);

    /// Submits; an iteration's first work on a queue waits for all before it.
    TimelinePoint submit(scope void delegate(CommandBuffer*) record, uint queue = 0,
        const(TimelinePoint)[] waits = null)
    {
        const first = !ordered[queue];
        ordered[queue] = true;
        return t.submit(record, queue, (first ? before : null) ~ waits);
    }

    /// The iteration is over.
    void finish()
    {
        t.finish();
        before = null;
        foreach (q, value; t.last)
            if (value)
                before ~= t.at(cast(uint) q, value);
        ordered = false;
    }

    // --- Commands -------------------------------------------------------------

    /// Fills `to` by a dispatch that takes a while.
    void fill(CommandBuffer* c, Words to, uint seed, uint work, uint mode = 0, uint width = 0)
    {
        const count = to.count;
        bindPso(c, t.programs.fill);
        dispatch(c, t.root(CorpusRoot(destination: to.pointer, count: count, seed: seed, work: work, mode: mode,
            width: width), touch(to.range, Stage.none, Access.shaderWrite)), Uint32x3((count + 63) / 64, 1, 1));
    }

    /// Copies by a dispatch.
    void copy(CommandBuffer* c, Words to, Words from, uint work = 0, bool backwards = false)
    {
        const count = to.count;
        bindPso(c, t.programs.copy);
        dispatch(c, t.root(CorpusRoot(source: from.pointer, destination: to.pointer, count: count, seed: t.seed,
            work: work, mode: backwards), touch(from.range, Stage.none, Access.shaderRead),
            touch(to.range, Stage.none, Access.shaderWrite)), Uint32x3((count + 63) / 64, 1, 1));
    }

    /// Copies what a slot's texture holds to `y`, by a dispatch.
    void sample(CommandBuffer* c, uint slot, uint work = 0)
    {
        bindPso(c, t.programs.sample);
        dispatch(c, t.root(CorpusRoot(destination: y.pointer, seed: t.seed, work: work, width: sizes.width,
            slot: slot), t.sampled(slot) ~ touch(y[0 .. texels].range, Stage.none, Access.shaderWrite)),
            Uint32x3(sizes.width / 64, sizes.width, 1));
    }

    /// Paints all of `view` in the seed's colour.
    void paint(CommandBuffer* c, RenderView* view, uint seed, uint work, LoadOp load = LoadOp.clear)
    {
        ColorAttachment[1] colors = [ColorAttachment(view, load)];
        RenderPassDesc pass = { colors: colors[] };
        beginRenderPass(c, pass);
        bindPso(c, t.programs.paint);
        draw(c, t.root(CorpusRoot(seed: seed, work: work, width: sizes.width)), DrawDesc(3));
        endRenderPass(c);
    }

    /// Draws whose vertex shader is all they are for.
    void vertices(CommandBuffer* c, scope void delegate() draws)
    {
        ColorAttachment[1] colors = [ColorAttachment(speckView, LoadOp.clear)];
        RenderPassDesc pass = { colors: colors[] };
        beginRenderPass(c, pass);
        bindPso(c, t.programs.markVertices);
        draws();
        endRenderPass(c);
    }

    /// Marks the vertices it is given in `y`.
    ulong marks(uint count)
        => t.root(CorpusRoot(destination: y.pointer, seed: t.seed),
            touch(y[0 .. count].range, Stage.none, Access.shaderWrite));

    /// Makes what the GPU wrote visible to the host (RHS3).
    void toHost(CommandBuffer* c, Stage stage, Access access)
    {
        barrier(c, stage, access, Stage.host, Access.hostRead);
    }

    /// ditto: what a dispatch wrote
    void toHost(CommandBuffer* c)
    {
        toHost(c, Stage.compute, Access.shaderWrite);
    }

    /// Checks `count` words of `y`.
    void expect(size_t count, scope uint delegate(size_t) expected, size_t line = __LINE__)
    {
        t.expect(y[0 .. count], expected, __FILE__, line);
    }
}

enum uint reds = 0xff00_00ff, greens = 0xff00_ff00;

/// What the fill's mode 0 writes.
uint valueOf(uint seed, size_t i) => seed * 0x9E37_79B1 + cast(uint) i;

/// The seed's colour; each byte survives the texture.
uint colorOf(uint seed) => seed | 0xff00_0000;

/// One scenario. `run` is given the variant's place in `variants`.
struct Scenario
{
    string name;
    string[] variants; /// The correct one first.
    void function(ref Ground g, size_t variant) run;
    bool twoQueues;
}

immutable Scenario[18] corpus = [
    // A dispatch and a dispatch: read after write, write after read, and write after write.
    Scenario("computeRaw", ["correct", "none"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words;
        g.submit((c) {
            g.fill(c, g.x[0 .. n], seed, g.sizes.work);
            if (variant == 0)
                barrier(c, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
            g.copy(c, g.y[0 .. n], g.x[0 .. n], 0, true);
            g.toHost(c);
        });
        g.finish();
        g.expect(n, i => valueOf(seed, i));
    }),
    Scenario("computeWar", ["correct", "none"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words;
        g.t.hostWrites(g.upload[0 .. n].range);
        foreach (i, ref word; g.upload.cpu[0 .. n])
            word = valueOf(seed, i);
        g.submit((c) {
            g.copy(c, g.y[0 .. n], g.upload[0 .. n], g.sizes.work); // reads late
            if (variant == 0)
                barrier(c, Stage.compute, Access.none, Stage.compute, Access.none);
            g.fill(c, g.upload[0 .. n], seed + 1, 0); // writes at once
            g.toHost(c);
        });
        g.finish();
        g.expect(n, i => valueOf(seed, i));
    }),
    Scenario("computeWaw", ["correct", "none"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words;
        g.submit((c) {
            g.fill(c, g.y[0 .. n], seed, g.sizes.work);
            if (variant == 0)
                barrier(c, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderWrite);
            g.fill(c, g.y[0 .. n], seed + 1, 0); // it must win
            g.toHost(c);
        });
        g.finish();
        g.expect(n, i => valueOf(seed + 1, i));
    }),

    // A dispatch writes what the front of a later command reads.
    Scenario("indirectDispatch", ["correct", "none", "weak"], (ref g, variant) {
        const seed = g.t.seed, groups = countOf(seed), most = 201 * 64;
        g.submit((c) {
            g.fill(c, g.arguments[0 .. 3], groups, g.sizes.work * 4, 1);
            before(c, variant, Stage.indirect, Access.indirectRead);
            bindPso(c, g.t.programs.mark);
            dispatchIndirect(c, g.t.root(CorpusRoot(destination: g.y.pointer, count: most, seed: seed),
                touch(g.y[0 .. most].range, Stage.none, Access.shaderWrite)), g.arguments[0 .. 3].range);
            g.toHost(c);
        });
        g.finish();
        g.expect(groups * 64, i => seed);
        if (!g.t.captured)
            assert(g.y.cpu[groups * 64] != seed);
    }),
    Scenario("indirectDraw", ["correct", "none", "weak"], (ref g, variant) {
        const seed = g.t.seed, count = 3 * countOf(seed);
        g.submit((c) {
            g.fill(c, g.arguments[0 .. 4], count, g.sizes.work * 4, 2);
            before(c, variant, Stage.indirect, Access.indirectRead);
            g.vertices(c, () => drawIndirect(c, g.marks(603), IndirectRange(g.arguments[0 .. 4].range)));
            g.toHost(c, Stage.vertex, Access.shaderWrite);
        });
        g.finish();
        g.expect(count, i => seed);
        if (!g.t.captured)
            assert(g.y.cpu[count] != seed);
    }),
    Scenario("index", ["correct", "none", "weak"], (ref g, variant) {
        // Which half of the vertices is named differs from seed to seed.
        const seed = g.t.seed, pool = g.sizes.words, count = pool / 2 / 3 * 3;
        g.submit((c) {
            g.fill(c, g.x[0 .. count], seed * 3, g.sizes.work, 3, pool);
            before(c, variant, Stage.indexInput, Access.indexRead);
            g.vertices(c, () => drawIndexed(c, g.marks(pool), g.x[0 .. count].range, IndexType.uint32,
                DrawIndexedDesc(count)));
            g.toHost(c, Stage.vertex, Access.shaderWrite);
        });
        g.finish();
        auto named = new bool[pool];
        foreach (i; 0 .. count)
            named[(i * 7 + seed * 3) % pool] = true;
        g.expect(pool, i => named[i] ? seed : g.t.captured ? 0 : g.y.cpu[i]);
    }),
    Scenario("vertexPull", ["correct", "none", "weak"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words / 3 * 3;
        g.submit((c) {
            g.fill(c, g.x[0 .. n], seed, g.sizes.work);
            before(c, variant, Stage.vertex, Access.shaderRead, Stage.fragment);
            g.vertices(c, () => draw(c, g.t.root(CorpusRoot(source: g.x.pointer, destination: g.y.pointer, mode: 1),
                touch(g.x[0 .. n].range, Stage.none, Access.shaderRead),
                touch(g.y[0 .. n].range, Stage.none, Access.shaderWrite)), DrawDesc(n)));
            g.toHost(c, Stage.vertex, Access.shaderWrite);
        });
        g.finish();
        g.expect(n, i => valueOf(seed, i));
    }),

    // A pass or a copy writes a texture, and something reads it or writes it again.
    Scenario("renderSample", ["correct", "none", "weak"], (ref g, variant) {
        const color = colorOf(g.t.seed);
        g.submit((c) {
            g.paint(c, g.targetView, color, g.sizes.paintWork);
            if (variant != 1)
                barrier(c, Stage.colorOutput, Access.colorWrite, variant == 0 ? Stage.compute : Stage.fragment,
                    Access.shaderRead);
            g.sample(c, 0);
            g.toHost(c);
        });
        g.finish();
        g.expect(g.texels, i => color);
    }),
    Scenario("renderCopy", ["correct", "none"], (ref g, variant) {
        const color = colorOf(g.t.seed);
        g.submit((c) {
            g.paint(c, g.targetView, color, g.sizes.paintWork);
            if (variant == 0)
                barrier(c, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
            copyTextureToMemory(c, g.y[0 .. g.texels].range, g.target, g.region);
            g.toHost(c, Stage.transfer, Access.transferWrite);
        });
        g.finish();
        g.expect(g.texels, i => color);
    }),
    Scenario("renderRender", ["correct", "none"], (ref g, variant) {
        const seed = g.t.seed;
        g.submit((c) {
            g.paint(c, g.targetView, colorOf(seed), g.sizes.paintWork);
            if (variant == 0)
                barrier(c, Stage.colorOutput, Access.colorWrite, Stage.colorOutput,
                    Access.colorRead | Access.colorWrite);
            g.paint(c, g.targetView, colorOf(seed + 1), 0, LoadOp.load); // it must win
            barrier(c, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
            copyTextureToMemory(c, g.y[0 .. g.texels].range, g.target, g.region);
            g.toHost(c, Stage.transfer, Access.transferWrite);
        });
        g.finish();
        g.expect(g.texels, i => colorOf(seed + 1));
    }),
    Scenario("copySample", ["correct", "none"], (ref g, variant) {
        const color = colorOf(g.t.seed);
        g.t.hostWrites(g.upload[0 .. g.texels].range);
        g.upload.cpu[0 .. g.texels] = color;
        g.submit((c) {
            copyMemoryToTexture(c, g.target, g.region, g.upload[0 .. g.texels].range);
            if (variant == 0)
                barrier(c, Stage.transfer, Access.transferWrite, Stage.compute, Access.shaderRead);
            g.sample(c, 0);
            g.toHost(c);
        });
        g.finish();
        g.expect(g.texels, i => color);
    }),
    Scenario("copyCopy", ["correct", "none"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words;
        g.t.hostWrites(g.upload[0 .. n].range);
        foreach (i, ref word; g.upload.cpu[0 .. n])
            word = valueOf(seed, i);
        g.submit((c) {
            copyMemory(c, g.x[0 .. n].range, g.upload[0 .. n].range);
            if (variant == 0)
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
            copyMemory(c, g.y[0 .. n].range, g.x[0 .. n].range);
            g.toHost(c, Stage.transfer, Access.transferWrite);
        });
        g.finish();
        g.expect(n, i => valueOf(seed, i));
    }),

    // The host against work in flight.
    Scenario("hostWrite", ["correct", "none"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words;
        g.t.hostWrites(g.upload[0 .. n].range);
        foreach (i, ref word; g.upload.cpu[0 .. n])
            word = valueOf(seed, i);
        const point = g.submit((c) {
            g.copy(c, g.y[0 .. n], g.upload[0 .. n], g.sizes.work); // reads late
            g.toHost(c);
        });
        if (variant == 0)
            g.t.wait(point);
        g.t.hostWrites(g.upload[0 .. n].range); // the next frame's
        foreach (i, ref word; g.upload.cpu[0 .. n])
            word = valueOf(seed + 1, i);
        g.finish();
        g.expect(n, i => valueOf(seed, i));
    }),
    Scenario("readback", ["correct", "noWait", "noHostBarrier"], (ref g, variant) {
        const seed = g.t.seed, n = g.sizes.words;
        const point = g.submit((c) {
            g.fill(c, g.y[0 .. n], seed, g.sizes.work);
            if (variant != 2)
                g.toHost(c);
        });
        if (variant != 1)
            g.t.wait(point);
        g.expect(n, i => valueOf(seed, i));
        g.finish();
    }),
    Scenario("descriptorReuse", ["correct", "none"], (ref g, variant) {
        g.t.writeSlot(1, g.red);
        const point = g.submit((c) {
            g.sample(c, 1, g.sizes.work); // reads the slot late
            g.toHost(c);
        });
        if (variant == 0)
            g.t.wait(point);
        g.t.writeSlot(1, g.green); // the next frame's
        g.finish();
        g.expect(g.texels, i => reds);
    }),

    // Two textures by turns over the same bytes, and two submissions.
    Scenario("alias", ["correct", "noBarrier", "noInit"], (ref g, variant) {
        const seed = g.t.seed;
        g.t.hostWrites(g.upload[0 .. g.texels].range);
        g.upload.cpu[0 .. g.texels] = colorOf(seed + 1);
        auto a = g.t.texture(g.desc, g.shared_), b = g.t.texture(g.desc, g.shared_);
        auto view = g.t.view(a);
        g.submit((c) {
            initializeTexture(c, a);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.colorOutput, Access.colorWrite);
            g.paint(c, view, colorOf(seed), g.sizes.paintWork); // its last use, which takes a while
            if (variant != 1)
                barrier(c, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferWrite);
            if (variant != 2)
            {
                initializeTexture(c, b);
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            }
            copyMemoryToTexture(c, b, g.region, g.upload[0 .. g.texels].range);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
            copyTextureToMemory(c, g.y[0 .. g.texels].range, b, g.region);
            g.toHost(c, Stage.transfer, Access.transferWrite);
        });
        g.finish();
        g.expect(g.texels, i => colorOf(seed + 1));
        g.t.drop(a);
        g.t.drop(b);
    }),
    Scenario("timeline", ["correct", "none"], (ref g, variant) => twoSubmissions(g, 0, variant == 0)),
    Scenario("crossQueue", ["correct", "none"], (ref g, variant) => twoSubmissions(g, 1, variant == 0), true),
];

/// Work on `queue`, and on queue 0 what reads its result.
void twoSubmissions(ref Ground g, uint queue, bool waits)
{
    const seed = g.t.seed, n = g.sizes.words;
    const point = g.submit((c) { g.fill(c, g.x[0 .. n], seed, g.sizes.work); }, queue);
    g.submit((c) {
        g.copy(c, g.y[0 .. n], g.x[0 .. n], 0, true);
        g.toHost(c);
    }, 0, waits ? [point] : null);
    g.finish();
    g.expect(n, i => valueOf(seed, i));
}

/// A count from 1 to 200 that differs from the last iteration's.
uint countOf(uint seed) => 1 + seed / 2 * 37 % 200;

/// Variant 0's barrier before what reads a dispatch's result; variant 2's, whose
/// second side is a stage that does not read it, or the wrong access.
void before(CommandBuffer* c, size_t variant, Stage stage, Access access, Stage wrong = Stage.compute)
{
    if (variant == 0)
        barrier(c, Stage.compute, Access.shaderWrite, stage, access);
    else if (variant == 2)
        barrier(c, Stage.compute, Access.shaderWrite, wrong, Access.shaderRead);
}

/// How many of the variants are broken, in all.
@("rhi.vulkan.corpus.counts")
@safe pure nothrow unittest
{
    size_t broken;
    foreach (ref scenario; corpus)
        broken += scenario.variants.length - 1;
    assert(broken == 25);
}

/// Every correct variant gives its values on the driver, over and over, and is
/// clean to the model. A GPU without a second queue skips the last, and says so
/// (oracle 4).
static foreach (gpu; EnumMembers!Gpu)
    static foreach (i, scenario; corpus)
        @("rhi.vulkan.corpus." ~ scenario.name ~ "." ~ __traits(identifier, gpu))
        @system unittest
        {
            run(i, gpu, gpu == Gpu.discrete ? Sizes.init : gpu == Gpu.integrated ? medium : small,
                gpu == Gpu.lavapipe ? 6 : 12);
        }

/// Runs the correct variant, natively.
void run(size_t i, Gpu gpu, Sizes sizes, size_t iterations)
{
    auto g = Ground.make(gpu, Reach.native, sizes, corpus[i].twoQueues);
    foreach (_; 0 .. iterations)
        corpus[i].run(g, 0);
    assert(g.t.verdict.clean, text(g.t.verdict));
}

/// ditto, at P3's sizes and as often as P3 did: a tenth of it under
/// AddressSanitizer, where one scenario would take longer than a device may
/// stay open
@("rhi.vulkan.corpus.stress.discrete")
@slow
@system unittest
{
    version (LDC_AddressSanitizer)
        enum rounds = 20;
    else
        enum rounds = 200;
    foreach (i; 0 .. corpus.length)
        run(i, Gpu.discrete, large, rounds);
}

/// ditto
@("rhi.vulkan.corpus.stress.lavapipe")
@slow
@system unittest
{
    foreach (i, ref scenario; corpus)
        if (!scenario.twoQueues)
            run(i, Gpu.lavapipe, Sizes(1 << 14, 200, 256, 20), 50);
}

/// On two queues each submission waits for both of the iteration before, of which
/// one wait may do, and the host sees both, of which one covers the other. Besides
/// those nothing is needless: not the consumer's wait for its producer, its last,
/// nor every wait of any submission but the first.
void checkWaits(const(Step)[] steps, size_t setup, string[] extra, string where)
{
    assert(extra.all!(edge => edge.canFind(": wait for ") || edge.canFind(": observation of ")), text(where, extra));
    size_t submissions;
    foreach (i, ref step; steps[setup .. $])
    {
        if (step.kind != Step.Kind.submit)
            continue;
        bool needless(size_t w) => extra.canFind(text("step ", setup + i, ": wait for ", step.job.waits[w]));
        const waits = step.job.waits.length;
        if (submissions++ % 2)
            assert(!needless(waits - 1), text(where, "the wait for the producer is needless: ", extra));
        else if (submissions > 1)
            assert(!waits.iota.all!needless, text(where, "no wait is missed: ", extra));
    }
    assert(submissions == 4);
}

/// Every broken variant is taken before the native call and is found out: each by
/// one report of the kind it owes. The correct ones, taken the same way, are
/// clean, and miss every edge that is left out of them, but for those to the
/// setup, whose textures some do not use.
@("rhi.vulkan.corpus.broken")
@system unittest
{
    auto g = Ground.make(Gpu.lavapipe, Reach.captured, small, true);
    const setup = g.t.steps.length;
    foreach (ref scenario; corpus)
        foreach (variant, name; scenario.variants)
        {
            g.t.steps.length = setup; // what other variants did is no part of this one
            foreach (_; 0 .. variant == 0 ? 2 : 1)
                scenario.run(g, variant);
            const host = scenario.name == "hostWrite" || scenario.name == "readback"
                || scenario.name == "descriptorReuse";
            const expected = variant == 0 ? Findings.init : name == "noInit" ? Findings(uninitialized: 1)
                // Each access of a pass is one to its target: a clear or a load, a
                // draw's and a store. Here the old pass against each access of the
                // new texture, and the two initializations.
                : name == "noBarrier" ? Findings(hazards: 3 * 3 + 1)
                : scenario.name == "renderRender" ? Findings(hazards: 3 * 3)
                : scenario.name == "renderSample" || scenario.name == "renderCopy" ? Findings(hazards: 3)
                : host ? Findings(hostHazards: 1) : Findings(hazards: 1);
            const where = text(scenario.name, ", ", name, ": ");
            assert(g.t.verdict == expected, text(where, g.t.verdict));
            assert(g.t.k.f.hooks.count("QueueSubmit2") == 0, where);
            if (variant == 0 && scenario.twoQueues)
                checkWaits(g.t.steps, setup, needless(g.t.steps, g.t.offered), where);
            else if (variant == 0)
            {
                // A wait for an earlier variant's work is one for the setup too.
                const extra = needless(g.t.steps, g.t.offered);
                const first = text("(0, ", g.t.steps[setup .. $].filter!(s => s.kind == Step.Kind.submit).front
                    .job.completion.value - 1, ")");
                assert(extra.all!(edge => edge.endsWith("(0, 1)") || edge.endsWith(first)), text(where, extra));
            }
        }
}
