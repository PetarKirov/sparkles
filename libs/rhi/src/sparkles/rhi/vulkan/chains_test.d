/**
Oracle 30's chains of suspended passes
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing)): what the model of
the recorded commands says of each at its `submit` (RHC5). None reaches a driver.
*/
module sparkles.rhi.vulkan.chains_test;

version (unittest):

import std.conv : text;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.kit_test : whole;
import sparkles.rhi.vulkan.track_test : Queues, Reach, Track;

private:

/// What the passes attach.
struct Attached
{
    RenderView* red, again, green; /// Two views of one subresource, and another.
    RenderView* depth, both, stencil; /// Of each set of aspects.
    Texture* other; /// Nothing attaches it.
}

/// Two segments, and what is recorded between them.
struct Case
{
    string name;
    bool broken;
    /// Changes the second segment from a copy of the first, and maybe both.
    void function(ref Attached, ref Segment first, ref Segment second) change = (ref _, ref a, ref b) {};
    void function(ref Attached, ref Track, CommandBuffer*) between;
}

/// A pass whose colours may be changed.
struct Segment
{
    ColorAttachment[] colors;
    RenderPassDesc pass;

    Segment dup() => Segment(colors.dup, pass);
}

/// Gives both segments a depth-stencil attachment.
void deepen(ref Segment a, ref Segment b, DepthStencilAttachment first, DepthStencilAttachment second)
{
    a.pass.depthStencil = first;
    b.pass.depthStencil = second;
}

float floatOf(uint bits) => *cast(float*) &bits;

alias D = DepthStencilAttachment;
enum L = LoadOp.load, C = LoadOp.clear, S = StoreOp.store, X = StoreOp.discard;

immutable Case[] cases = [
    Case("as it was", false),
    Case("no suspension", false, (ref _, ref a, ref b) { a.pass.suspends = b.pass.resumes = false; }),
    Case("resumes alone", true, (ref _, ref a, ref b) { a.pass.suspends = false; }),
    Case("does not resume", true, (ref _, ref a, ref b) { b.pass.resumes = false; }),
    Case("suspends last", true, (ref _, ref a, ref b) { b.pass.suspends = true; }),
    Case("resumes first", true, (ref _, ref a, ref b) { a.pass.resumes = true; }),
    Case("a copy between", true, between: (ref v, ref t, c) { initializeTexture(c, v.other); }),
    Case("a barrier between", true, between: (ref _, ref t, c) {
        barrier(c, Stage.transfer, Access.none, Stage.transfer, Access.none);
    }),
    Case("a heap between", true, between: (ref _, ref t, c) { setTextureDescriptorHeap(c, t.slots); }),

    // What leaves nothing breaks nothing: the last two are wrong where they stand,
    // for the place of the one and the missing PSO of the other (RHI-D255).
    Case("a copy of no bytes between", false, between: (ref _, ref t, c) {
        copyMemory(c, GpuRange(4096, 0), GpuRange(8192, 0));
    }),
    Case("a setter between", false, between: (ref _, ref t, c) { setScissor(c, Scissor(0, 0, 1, 1)); }),
    Case("a dispatch of nothing between", false, between: (ref _, ref t, c) { dispatch(c, 0, Uint32x3(0, 1, 1)); }),
    Case("a PSO bound for it", true, between: (ref _, ref t, c) {
        bindPso(c, t.programs.fill);
        dispatch(c, 0, Uint32x3(0, 1, 1));
    }),

    // One thing of the second changed.
    Case("offset", true, (ref _, ref a, ref b) { b.pass.offset = Uint32x2(1, 0); b.pass.extent = Uint32x2(15, 16); }),
    Case("extent", true, (ref _, ref a, ref b) { b.pass.extent = Uint32x2(16, 15); }),
    Case("color load", true, (ref _, ref a, ref b) { b.colors[0].load = L; }),
    Case("color store", true, (ref _, ref a, ref b) { b.colors[0].store = X; }),
    Case("clear", true, (ref _, ref a, ref b) {
        a.colors[0].clear = [1, 0, 0, 1];
        b.colors[0].clear = [0, 1, 0, 1];
    }),
    Case("clear of zero and its negative", true, (ref _, ref a, ref b) { b.colors[1].clear[0] = -0.0f; }),
    Case("the views' order", true, (ref v, ref a, ref b) { b.colors[0].view = v.green; b.colors[1].view = v.red; }),
    Case("another view of it", true, (ref v, ref a, ref b) { b.colors[0].view = v.again; }),
    Case("one view fewer", true, (ref _, ref a, ref b) { b.colors.length = 1; }),
    Case("no depth", true, (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S), D())),
    Case("depth load", true, (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S), D(v.both, L, S))),
    Case("depth store", true, (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S), D(v.both, C, X))),
    Case("depth clear", true, (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S, 0), D(v.both, C, S, 1))),
    Case("depth clears that saturate alike", true,
        (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S, 1), D(v.both, C, S, 2))),
    Case("depth clears of two NaNs", true, (ref v, ref a, ref b)
        => deepen(a, b, D(v.both, C, S, floatOf(0x7fc0_0000)), D(v.both, C, S, floatOf(0x7fc0_0001)))),
    Case("stencil load", true, (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S, 1, C), D(v.both, C, S, 1, L))),
    Case("stencil store", true,
        (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S, 1, C, S), D(v.both, C, S, 1, C, X))),
    Case("stencil clear", true,
        (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S, 1, C, S, 3), D(v.both, C, S, 1, C, S, 4))),

    // What is ignored, or the same after all.
    Case("with depth", false, (ref v, ref a, ref b) => deepen(a, b, D(v.both, C, S, 1, C), D(v.both, C, S, 1, C))),
    Case("one NaN", false, (ref v, ref a, ref b)
        => deepen(a, b, D(v.both, C, S, floatOf(0x7fc0_0001)), D(v.both, C, S, floatOf(0x7fc0_0001)))),
    Case("the stencil of a depth view", false,
        (ref v, ref a, ref b) => deepen(a, b, D(v.depth, C, S, 1, C, S, 3), D(v.depth, C, S, 1, L, X, 4))),
    Case("the depth of a stencil view", false,
        (ref v, ref a, ref b) => deepen(a, b, D(v.stencil, C, S, 0, C), D(v.stencil, L, X, 1, C))),
    Case("clears of what is loaded", false, (ref v, ref a, ref b) {
        a.colors[0].load = b.colors[0].load = L;
        b.colors[0].clear = [1, 1, 1, 1];
        deepen(a, b, D(v.both, L, S, 0, L, S, 1), D(v.both, L, S, 1, L, S, 2));
    }),
    Case("the extent of 0 × 0", false, (ref _, ref a, ref b) { b.pass.extent = Uint32x2(16, 16); }),
];

/// Each case, recorded in one command buffer and in two, is one error at the
/// `submit` or none; and a `submit` refused for a buffer that failed has none.
@("rhi.vulkan.chains")
@system unittest
{
    auto t = Track.make(Gpu.lavapipe, Reach.captured, Queues(compute: 1));
    t.k.f.hooks.commands.items = null; // nobody looks at what the driver would be given
    Texture* texture(Format format)
    {
        const bool color = format == Format.rgba8Unorm;
        TextureDesc desc = { extent: Uint32x3(16, 16, 1), format: format, usage: color
            ? TextureUsage.colorAttachment | TextureUsage.transferDestination : TextureUsage.depthStencilAttachment };
        return t.texture(desc, t.textureHeap(getTextureSizeAlign(t.k.device, desc).size));
    }

    auto red = texture(Format.rgba8Unorm);
    auto v = Attached(t.view(red), t.view(red), t.view(texture(Format.rgba8Unorm)),
        t.view(texture(Format.d32Float)), t.view(texture(Format.d32FloatS8Uint)), t.view(texture(Format.s8Uint)),
        texture(Format.rgba8Unorm));

    // The submission of two segments, and another buffer where it must fail.
    void run(ref const Case one, bool split, bool poisoned)
    {
        auto first = Segment([ColorAttachment(v.red, C), ColorAttachment(v.green, C)], RenderPassDesc(suspends: true));
        auto second = first.dup;
        second.pass.suspends = false;
        second.pass.resumes = true;
        one.change(v, first, second);
        void segment(CommandBuffer* c, ref Segment s)
        {
            s.pass.colors = s.colors;
            beginRenderPass(c, s.pass);
            endRenderPass(c);
        }

        CommandBuffer*[] buffers;
        if (poisoned)
        {
            auto bad = t.begin();
            copyMemory(bad, GpuRange(4096, 16), GpuRange(8192, 32));
            t.end(bad, GpuError.invalidArgument);
            buffers ~= bad;
        }
        auto c = t.begin(empty: true);
        segment(c, first);
        if (one.between !is null)
            one.between(v, t, c);
        if (split)
        {
            t.end(c);
            buffers ~= c;
            c = t.begin(empty: true);
        }
        segment(c, second);
        t.end(c);
        t.submit(buffers ~ c);
    }

    foreach (ref one; cases)
        foreach (split; [false, true])
            foreach (poisoned; [false, true])
            {
                t.steps = null;
                run(one, split, poisoned);
                const where = text(one.name, split ? ", split" : "", poisoned ? ", poisoned" : "");
                assert(t.answered == (poisoned ? GpuError.invalidArgument : GpuError.none), where);
                assert(t.verdict.brokenChains == (one.broken && !poisoned), where);
                t.finish();
            }

    // A writes X; B, on its queue and after a barrier, all of X and Y; C, on
    // another and with no wait, reads both. A chain that B breaks hides A's write
    // and leaves none of its own, and one it keeps does both (RHI-D269).
    auto x = t.words(16), y = t.words(16), source = t.words(16), read = t.words(16);
    foreach (broken; [true, false])
    {
        enum T = Stage.transfer, w = Access.transferWrite;
        t.steps = null;
        t.submit((c) => copyMemory(c, x.range, source.range));
        auto b = t.begin();
        barrier(b, T, w, T, w);
        copyMemory(b, x.range, source.range);
        copyMemory(b, y.range, source.range);
        ColorAttachment[1] color = [ColorAttachment(v.red, C)];
        foreach (i; 0 .. 2)
        {
            beginRenderPass(b, RenderPassDesc(colors: color[], resumes: i && !broken, suspends: !i));
            endRenderPass(b);
        }
        t.end(b);
        t.submit([b]);
        t.submit((c) {
            copyMemory(c, read[0 .. 8].range, x[0 .. 8].range);
            copyMemory(c, read[8 .. 16].range, y[0 .. 8].range);
        }, 1);
        // Every pair is counted, so A with C too where B is between them.
        const found = t.verdict;
        assert(found.brokenChains == broken && found.hazards == (broken ? 1 : 3), text(found));
        t.finish();
    }

    // Left open by one submission and resumed by the next: an error of each.
    t.steps = null;
    ColorAttachment[1] colors = [ColorAttachment(v.red, C)];
    foreach (resumes; [false, true])
    {
        auto c = t.begin(empty: true);
        beginRenderPass(c, RenderPassDesc(colors: colors[], resumes: resumes, suspends: !resumes));
        endRenderPass(c);
        t.end(c);
        t.submit([c]);
        assert(t.verdict.brokenChains == 1 + resumes);
    }
    // Broken twice is one error.
    t.steps = null;
    auto c = t.begin(empty: true);
    foreach (_; 0 .. 2)
    {
        beginRenderPass(c, RenderPassDesc(colors: colors[], resumes: true));
        endRenderPass(c);
    }
    t.end(c);
    t.submit([c]);
    assert(t.verdict.brokenChains == 1);
    assert(t.k.f.hooks.count("QueueSubmit2") == 0);
    t.finish();
}
