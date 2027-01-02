/**
What draws leave in a target, computed on the CPU from the portable profile
($(LINK2 ../../../../../docs/specs/rhi/SPEC.md, specification), section 5;
$(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 13, 30 and
32).
*/
module sparkles.rhi.vulkan.scenes_test;

version (unittest):

import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.kit_test : anyAccess, Kit, whole;
import sparkles.rhi.vulkan.shaders_test : binary, SceneRoot, SceneVertex;

package(sparkles.rhi):

// ---------------------------------------------------------------------------
// The scene

enum uint width = 64, height = 48;
enum float[4] red = [1, 0, 0, 1], green = [0, 1, 0, 1], blue = [0, 0, 1, 1], white = [1, 1, 1, 1],
    yellow = [1, 1, 0, 1];

alias Corners = float[2][3];

/// A raster PSO of the scene's shaders.
RasterPsoDesc scenePso(ColorTargetDesc[] targets...)
    => RasterPsoDesc(vertex: ShaderStage(binary!"scene.vert", "vertexMain"),
        fragment: targets.length == 2 ? ShaderStage(binary!"scene_two.frag", "twoTargets")
            : ShaderStage(binary!"scene.frag", "fragmentMain"), colorTargets: targets.dup);

/// A target with what a scene is drawn from.
struct Canvas
{
    Kit* k;
    Texture* color, depth;
    RenderView* view, depthView;
    size_t used; /// Of the upload heap, since the last submission.

    static Canvas make(ref Kit k, bool deep = false, Format format = Format.rgba8Unorm)
    {
        Canvas canvas = { k: &k };
        TextureDesc desc = { extent: Uint32x3(width, height, 1), format: format,
            usage: TextureUsage.colorAttachment | TextureUsage.transferSource };
        canvas.color = k.texture(desc);
        canvas.view = k.view(canvas.color);
        if (deep)
        {
            desc.format = combined(k);
            desc.usage = TextureUsage.depthStencilAttachment;
            canvas.depth = k.texture(desc);
            canvas.depthView = k.view(canvas.depth);
        }
        return canvas;
    }

    /// The bytes of `item`, which the GPU will read.
    GpuRange put(T)(const(T)[] items)
    {
        const at = (used + 255) / 256 * 256;
        const bytes = cast(const(ubyte)[]) items;
        k.upload.cpu[at .. at + bytes.length] = bytes;
        used = at + bytes.length;
        return k.upload.range(at, bytes.length);
    }

    /// The root of triangles, each of a colour of its own, at a depth.
    ulong root(const(Corners)[] triangles, const(float[4])[] colors, const(float)[] depths, float[4] tint = white)
    {
        SceneVertex[] vertices;
        foreach (i, ref t; triangles)
            foreach (corner; t)
                vertices ~= SceneVertex(Float4([corner[0], corner[1], depths[i % $], 1]), Float4(colors[i % $]));
        return rootOf(vertices, tint);
    }

    /// ditto
    ulong rootOf(const(SceneVertex)[] vertices, float[4] tint = white)
    {
        const at = put(vertices).address;
        return put([SceneRoot(GpuPointer!SceneVertex(at), [0, 0], Float4(tint))]).address;
    }

    /// A pass over the canvas.
    RenderPassDesc pass(LoadOp load = LoadOp.clear, float[4] clear = [0, 0, 0, 1])
    {
        RenderPassDesc desc = { colors: [ColorAttachment(view, load, StoreOp.store, clear)],
            depthStencil: DepthStencilAttachment(depthView, load, StoreOp.store, 1, load, StoreOp.store, 0) };
        return desc;
    }

    /// Runs `record` after what came before it, and gives the pixels.
    const(uint)[] draws(scope void delegate(CommandBuffer*) record)
    {
        k.run((c) {
            settle(c);
            record(c);
        });
        used = 0;
        return k.read!uint(color, whole(width, height), width * height);
    }
}

/// Orders all attachment work against all that follows.
void settle(CommandBuffer* c)
{
    barrier(c, Stage.allCommands, anyAccess, Stage.allCommands, anyAccess);
}

/// The depth-stencil format the device has (RHG9).
Format combined(ref Kit k)
    => k.f.caps.formatUses(Format.d32FloatS8Uint) & FormatUse.stencilTarget ? Format.d32FloatS8Uint
        : Format.d24UnormS8Uint;

DepthStencilState* state(ref Kit k, DepthStencilDesc desc)
{
    auto made = createDepthStencilState(k.device, desc);
    assert(made !is null);
    k.atEnd({ destroyDepthStencilState(made); });
    return made;
}

/// A triangle over everything.
enum Corners everything = [[-1, -1], [3, -1], [-1, 3]];

// ---------------------------------------------------------------------------
// The model

/// Where a corner lands, in pixels: clip space's top left is the viewport's
/// (RHG13).
float[2] land(float[2] corner, Viewport v)
    => [v.x + (corner[0] + 1) / 2 * v.width, v.y + (corner[1] + 1) / 2 * v.height];

/// Twice the signed area of the corner `p` with an edge; above zero where the
/// three run clockwise in the image, whose y runs down.
float side(float[2] a, float[2] b, float[2] p) => (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);

/// Whether the centre of pixel (x, y) lies inside. No centre may lie within a
/// sixteenth of an edge.
bool covers(Corners t, Viewport v, uint x, uint y)
{
    import std.math : abs, sqrt;

    const float[2] p = [x + 0.5f, y + 0.5f];
    const a = land(t[0], v), b = land(t[1], v), c = land(t[2], v);
    bool above = true, below = true;
    foreach (edge; [[a, b], [b, c], [c, a]])
    {
        const float s = side(edge[0], edge[1], p);
        const length = sqrt((edge[1][0] - edge[0][0]) ^^ 2 + (edge[1][1] - edge[0][1]) ^^ 2);
        above &= s > 0;
        below &= s < 0;
        // Only an edge that runs by the centre matters.
        const along = ((p[0] - edge[0][0]) * (edge[1][0] - edge[0][0]) + (p[1] - edge[0][1])
            * (edge[1][1] - edge[0][1])) / length;
        assert(abs(s) / length > 1.0f / 16 || along < -1 || along > length + 1, text("a centre on an edge: ", x, " ", y));
    }
    return above || below;
}

bool clockwise(Corners t, Viewport v) => side(land(t[0], v), land(t[1], v), land(t[2], v)) > 0;

bool within(Scissor s, uint x, uint y) => x >= s.x && y >= s.y && x < s.x + s.width && y < s.y + s.height;

enum uint black = 0xff00_0000;

/// A colour of zeros and ones in an `rgba8Unorm` texel.
uint packed(float[4] color)
{
    uint texel;
    foreach (i, c; color)
    {
        assert(c == 0 || c == 1);
        texel |= cast(uint)(c * 255) << 8 * i;
    }
    return texel;
}

// ---------------------------------------------------------------------------
// Oracle 32

/// One triangle of unequal sides each way, near opposite corners of `v`. The
/// corners are whole pixels, and the sides have the slopes 6, -2/3 and 2/7: a
/// centre is never closer to one than 1/15 of a texel.
Corners ccwIn(Viewport v) => inClip([[3, 2], [7, 26], [31, 10]], v);

/// ditto: the other way, and turned about
Corners cwIn(Viewport v)
{
    const x = v.width - 2, y = v.height - 2;
    return inClip([[x, y], [x - 28, y - 8], [x - 4, y - 24]], v);
}

/// Pixels of a viewport in clip space.
Corners inClip(Corners pixels, Viewport v)
{
    foreach (ref corner; pixels)
        corner = [corner[0] / v.width * 2 - 1, corner[1] / v.height * 2 - 1];
    return pixels;
}

/// Both triangles under every cull mode, index width and viewport: which are
/// left, which side is the front and which depth they have, which later passes
/// over the whole target read from the stencil and the depth (RHG13, RHC6).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.scene." ~ __traits(identifier, gpu))
    @system unittest
    {
        static struct View
        {
            Viewport viewport;
            Scissor scissor;
        }

        static immutable View[] views = [
            View(Viewport(5, 3, 48, 40, 0.5, 1), Scissor(9, 6, 41, 35)), // off centre
            View(Viewport(0, 0, width, height), Scissor(0, 0, width, height)), // the whole area
            View(Viewport(13, 11, width - 13, height - 11), Scissor(0, 0, width, height)), // to its far corner
        ];
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k, deep: true);
        Pso*[CullMode.max + 1] psos;
        foreach (cull; EnumMembers!CullMode)
        {
            auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm));
            desc.depthStencilFormat = combined(k);
            desc.rasterization.cull = cull;
            psos[cull] = k.pso(desc);
        }
        DepthStencilDesc marking = { depthTest: true, depthWrite: true, depthCompare: CompareOp.less, stencilTest: true };
        marking.front = StencilFace(pass: StencilOp.replace, reference: 1);
        marking.back = StencilFace(pass: StencilOp.replace, reference: 2);
        auto marks = state(k, marking);
        DepthStencilState*[3] reads;
        foreach (i, ref s; reads)
        {
            DepthStencilDesc desc = { stencilTest: true };
            desc.front = desc.back = StencilFace(CompareOp.equal, reference: cast(ubyte) i);
            s = state(k, desc);
        }
        DepthStencilDesc behind = { depthTest: true, depthCompare: CompareOp.less };
        auto deeper = state(k, behind);
        static immutable float[4][3] marked = [blue, red, green];
        // The clockwise one comes first, and a first index past a wrong one.
        static immutable uint[7] order = [99, 3, 4, 5, 0, 1, 2];
        ushort[7] narrow;
        foreach (i, index; order)
            narrow[i] = cast(ushort) index;

        foreach (ref view; views)
            foreach (cull; EnumMembers!CullMode)
                foreach (wide; [false, true])
                {
                    const at = text(view, " ", cull, " ", wide);
                    const v = view.viewport;
                    const ccw = ccwIn(v), cw = cwIn(v);
                    assert(!clockwise(ccw, v) && clockwise(cw, v));
                    bool inside(Corners t, CullMode culled, uint x, uint y)
                        => cull != culled && within(view.scissor, x, y) && covers(t, v, x, y);
                    auto got = canvas.draws((c) {
                        const root = canvas.root([ccw, cw], [white, yellow], [0.25, 0.75]);
                        beginRenderPass(c, canvas.pass);
                        bindPso(c, psos[cull]);
                        setViewport(c, v);
                        setScissor(c, view.scissor);
                        setDepthStencil(c, marks);
                        if (wide)
                            drawIndexed(c, root, canvas.put(order[]), IndexType.uint32, DrawIndexedDesc(6, 1, 1));
                        else
                            drawIndexed(c, root, canvas.put(narrow[]), IndexType.uint16, DrawIndexedDesc(6, 1, 1));
                        endRenderPass(c);
                    });
                    foreach (i, pixel; got)
                    {
                        const x = cast(uint) i % width, y = cast(uint) i / width;
                        const expected = inside(ccw, CullMode.counterClockwise, x, y) ? 0xffff_ffff
                            : inside(cw, CullMode.clockwise, x, y) ? 0xff00_ffff : black;
                        assert(pixel == expected, text(at, " ", x, " ", y));
                    }
                    // The stencil, in each value's colour.
                    got = canvas.draws((c) {
                        beginRenderPass(c, canvas.pass(LoadOp.load));
                        bindPso(c, psos[CullMode.none]);
                        foreach (i, s; reads)
                        {
                            setDepthStencil(c, s);
                            draw(c, canvas.root([everything], [marked[i]], [0]), DrawDesc(3));
                        }
                        endRenderPass(c);
                    });
                    foreach (i, pixel; got)
                    {
                        const x = cast(uint) i % width, y = cast(uint) i / width;
                        const value = inside(ccw, CullMode.counterClockwise, x, y) ? 1
                            : inside(cw, CullMode.clockwise, x, y) ? 2 : 0;
                        assert(pixel == packed(marked[value]), text(at, " ", x, " ", y));
                    }
                    // The depth: a plane between the two is before the further one.
                    got = canvas.draws((c) {
                        beginRenderPass(c, canvas.pass(LoadOp.load));
                        bindPso(c, psos[CullMode.none]);
                        setDepthStencil(c, deeper);
                        const middle = v.minDepth + (v.maxDepth - v.minDepth) / 2;
                        draw(c, canvas.root([everything], [white], [middle]), DrawDesc(3));
                        endRenderPass(c);
                    });
                    foreach (i, pixel; got)
                    {
                        const x = cast(uint) i % width, y = cast(uint) i / width;
                        const near = inside(ccw, CullMode.counterClockwise, x, y);
                        assert(pixel == (near ? packed(marked[1]) : 0xffff_ffff), text(at, " ", x, " ", y));
                    }
                }
    }

BlendState blending(BlendFactor source, BlendFactor destination)
    => BlendState(true, BlendComponent(source, destination), BlendComponent(source, destination));

/// A pass starts with the whole area, no test and constants of zero, after a
/// pass that set them all (RHG14, RHP6).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.passStart." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k, deep: true);
        // What is written is the constant colour.
        auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm, BlendState(true,
            BlendComponent(BlendFactor.constantColor, BlendFactor.zero),
            BlendComponent(BlendFactor.constantAlpha, BlendFactor.zero))));
        desc.depthStencilFormat = combined(k);
        auto pso = k.pso(desc);
        DepthStencilDesc none = { depthTest: true, depthCompare: CompareOp.never, stencilTest: true };
        auto never = state(k, none);

        foreach (segments; [false, true])
        {
            const got = canvas.draws((c) {
                const root = canvas.root([everything], [white], [0.5]);
                auto first = canvas.pass(LoadOp.clear, white), second = canvas.pass(segments ? LoadOp.clear : LoadOp.load,
                    white);
                first.suspends = second.resumes = segments;
                beginRenderPass(c, first);
                bindPso(c, pso);
                setScissor(c, Scissor(0, 0, width, 8));
                draw(c, root, DrawDesc(3)); // no setter called for the constants: zero
                setBlendConstants(c, [1, 0, 1, 1]);
                setScissor(c, Scissor(0, 8, width, 8));
                draw(c, root, DrawDesc(3));
                setViewport(c, Viewport(0, 0, 4, 4));
                setScissor(c, Scissor(0, 0, 4, 4));
                setDepthStencil(c, never);
                endRenderPass(c);
                if (!segments)
                    settle(c);
                beginRenderPass(c, second);
                bindPso(c, pso);
                setScissor(c, Scissor(0, 16, width, height - 16));
                draw(c, root, DrawDesc(3));
                endRenderPass(c);
            });
            foreach (i, pixel; got)
            {
                const y = i / width;
                assert(pixel == (y < 8 || y >= 16 ? 0 : 0xffff_00ff), text(segments, " ", i));
            }
        }
        // And the scissor and the viewport, left alone.
        const got = canvas.draws((c) {
            const root = canvas.root([everything], [white], [0.5]);
            foreach (i; 0 .. 2)
            {
                beginRenderPass(c, canvas.pass(LoadOp.clear, white));
                bindPso(c, pso);
                draw(c, root, DrawDesc(3));
                setScissor(c, Scissor(1, 1, 1, 1));
                setViewport(c, Viewport(1, 1, 1, 1));
                setDepthStencil(c, never);
                endRenderPass(c);
                settle(c);
            }
        });
        foreach (i, pixel; got)
            assert(pixel == 0, text(i));
    }

/// Draws under a scissor without width or height change no pixel, at the area's
/// far corner too, and a PSO bound meanwhile is the next draw's (RHG13).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.emptyScissor." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k);
        auto all = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm)));
        auto onlyGreen = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm, BlendState.init, 2)));
        const got = canvas.draws((c) {
            const root = canvas.root([everything], [white], [0.5]);
            auto pass = canvas.pass;
            pass.offset = Uint32x2(8, 8);
            beginRenderPass(c, pass);
            bindPso(c, all);
            setScissor(c, Scissor(8, 8, 8, 40));
            draw(c, root, DrawDesc(3));
            bindPso(c, onlyGreen);
            setScissor(c, Scissor(16, 8, 0, 40));
            draw(c, root, DrawDesc(3));
            setScissor(c, Scissor(width, height, 0, 0));
            draw(c, root, DrawDesc(3));
            setScissor(c, Scissor(32, 8, 8, 40));
            draw(c, root, DrawDesc(3));
            endRenderPass(c);
        });
        foreach (i, pixel; got)
        {
            const x = cast(uint) i % width, y = cast(uint) i / width;
            if (x < 8 || y < 8)
                continue; // outside the area, and never written
            assert(pixel == (x < 16 ? 0xffff_ffff : x >= 32 && x < 40 ? 0xff00_ff00 : black), text(x, " ", y));
        }
    }

// ---------------------------------------------------------------------------
// Oracle 13

/// A quad as a strip and as a list covers the same pixels (RHP5).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.stripAndList." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k);
        auto list = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm)));
        auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm));
        desc.topology = Topology.triangleStrip;
        auto strip = k.pso(desc);
        // Left, top, right and bottom, in clip space.
        static immutable float[4][] quads = [[-0.9, -0.8, -0.23, 0.11], [-0.1, -0.77, 0.83, -0.2], [-0.4, 0.3, 0.9, 0.93]];
        static immutable float[4][] colors = [red, green, blue];
        static immutable uint[6] order = [0, 1, 2, 2, 1, 3];
        const(uint)[][2] got;
        foreach (i, ref image; got)
            image = canvas.draws((c) {
                beginRenderPass(c, canvas.pass);
                bindPso(c, i ? strip : list);
                foreach (j, q; quads)
                {
                    SceneVertex[] corners;
                    foreach (corner; [[q[0], q[1]], [q[0], q[3]], [q[2], q[1]], [q[2], q[3]]])
                        corners ~= SceneVertex(Float4([corner[0], corner[1], 0.5, 1]), Float4(colors[j]));
                    SceneVertex[] six;
                    foreach (index; order)
                        six ~= corners[index];
                    draw(c, canvas.rootOf(i ? corners : six), DrawDesc(i ? 4 : 6));
                }
                endRenderPass(c);
            });
        size_t drawn;
        foreach (pixel; got[0])
            drawn += pixel != black;
        assert(got[0] == got[1] && drawn > 500);
    }

/// One PSO whose constants switch between drawing over and erasing leaves what
/// two PSOs leave (RHP6).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.blendConstantErase." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k);
        alias F = BlendFactor;
        auto one = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm, blending(F.constantColor, F.oneMinusSourceAlpha))));
        auto over = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm, blending(F.one, F.oneMinusSourceAlpha))));
        auto erase = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm, blending(F.zero, F.oneMinusSourceAlpha))));
        // Premultiplied, half transparent.
        static immutable float[4][4] colors = [[0.5, 0.25, 0, 0.5], [0.75, 0.75, 0.75, 0.75], [0, 0, 0.25, 0.25], white];
        const(uint)[][2] got;
        foreach (i, ref image; got)
            image = canvas.draws((c) {
                beginRenderPass(c, canvas.pass(LoadOp.clear, [0.25, 0.5, 0.75, 1]));
                foreach (j, color; colors)
                {
                    const erases = j % 2 == 1;
                    bindPso(c, i == 0 ? one : erases ? erase : over);
                    if (i == 0)
                        setBlendConstants(c, erases ? [0, 0, 0, 0] : [1, 1, 1, 1]);
                    setScissor(c, Scissor(cast(uint) j * 8, cast(uint) j * 6, 40, 30));
                    draw(c, canvas.root([everything], [color], [0.5]), DrawDesc(3));
                }
                endRenderPass(c);
            });
        assert(got[0] == got[1]);
        assert(got[0][20 * width + 30] != got[0][0] && got[0][(height - 1) * width + width - 1] != got[0][20 * width + 20]);
    }

/// Depth and stencil states switched from draw to draw leave what the same
/// draws leave in passes and PSOs of their own, and what the CPU computes
/// (RHP7).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.depthStencilStates." ~ __traits(identifier, gpu))
    @system unittest
    {
        import std.random : Mt19937, uniform;

        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k, deep: true);
        auto rng = Mt19937(13);
        auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm));
        desc.depthStencilFormat = combined(k);
        enum count = 64;
        auto shared_ = k.pso(desc);
        Pso*[8] own;
        foreach (ref pso; own)
            pso = k.pso(desc);

        static struct Draw
        {
            DepthStencilDesc desc;
            DepthStencilState* state;
            bool front; /// Which side it shows, and so which face's state it meets.
            Scissor area;
            float depth;
            float[4] color;
        }

        StencilFace face()
        {
            return StencilFace(uniform!CompareOp(rng), uniform!StencilOp(rng), uniform!StencilOp(rng),
                uniform!StencilOp(rng), cast(ubyte) uniform(0, 4, rng));
        }

        Draw[count] draws;
        foreach (ref d; draws)
        {
            d.desc = DepthStencilDesc(uniform(0, 3, rng) != 0, uniform(0, 2, rng) != 0, uniform!CompareOp(rng),
                uniform(0, 3, rng) != 0, cast(ubyte) uniform(1, 4, rng), cast(ubyte) uniform(1, 256, rng), face(), face());
            d.state = state(k, d.desc);
            d.front = uniform(0, 2, rng) != 0;
            const x = uniform(0, width / 2, rng), y = uniform(0, height / 2, rng);
            d.area = Scissor(x, y, uniform(8, width - x, rng), uniform(8, height - y, rng));
            d.depth = uniform(1, 8, rng) / 8.0f;
            d.color = [uniform(0, 2, rng), uniform(0, 2, rng), uniform(0, 2, rng), 1];
        }

        // Clockwise in the image is the back.
        static immutable Corners turned = [everything[0], everything[2], everything[1]];
        assert(clockwise(everything, Viewport(0, 0, width, height))
            && !clockwise(turned, Viewport(0, 0, width, height)));
        uint model(uint x, uint y)
        {
            uint pixel = black;
            float depth = 1;
            ubyte stencil;
            static bool holds(T)(CompareOp op, T a, T b)
            {
                with (CompareOp) final switch (op)
                {
                case never: return false;
                case less: return a < b;
                case equal: return a == b;
                case lessEqual: return a <= b;
                case greater: return a > b;
                case notEqual: return a != b;
                case greaterEqual: return a >= b;
                case always: return true;
                }
            }

            foreach (ref d; draws)
            {
                if (!within(d.area, x, y))
                    continue;
                const s = d.desc;
                const f = d.front ? s.front : s.back;
                ubyte apply(StencilOp op)
                {
                    with (StencilOp) final switch (op)
                    {
                    case keep: return stencil;
                    case zero: return 0;
                    case replace: return f.reference;
                    case incrementClamp: return stencil == 255 ? 255 : cast(ubyte)(stencil + 1);
                    case decrementClamp: return stencil == 0 ? 0 : cast(ubyte)(stencil - 1);
                    case invert: return cast(ubyte) ~cast(int) stencil;
                    case incrementWrap: return cast(ubyte)(stencil + 1);
                    case decrementWrap: return cast(ubyte)(stencil - 1);
                    }
                }

                const passes = !s.stencilTest
                    || holds(f.compare, f.reference & s.stencilReadMask, stencil & s.stencilReadMask);
                const near = !s.depthTest || holds(s.depthCompare, d.depth, depth);
                if (s.stencilTest)
                {
                    const next = apply(!passes ? f.fail : near ? f.pass : f.depthFail);
                    stencil = cast(ubyte)((stencil & ~s.stencilWriteMask) | (next & s.stencilWriteMask));
                }
                if (!passes || !near)
                    continue;
                if (s.depthTest && s.depthWrite)
                    depth = d.depth;
                pixel = packed(d.color);
            }
            return pixel;
        }

        void one(CommandBuffer* c, ref Draw d)
        {
            setDepthStencil(c, d.state);
            setScissor(c, d.area);
            draw(c, canvas.root([d.front ? turned : everything], [d.color], [d.depth]), DrawDesc(3));
        }

        const together = canvas.draws((c) {
            beginRenderPass(c, canvas.pass);
            bindPso(c, shared_);
            foreach (ref d; draws)
                one(c, d);
            endRenderPass(c);
        });
        const apart = canvas.draws((c) {
            foreach (i, ref d; draws)
            {
                beginRenderPass(c, canvas.pass(i ? LoadOp.load : LoadOp.clear));
                bindPso(c, own[i % $]);
                one(c, d);
                endRenderPass(c);
                settle(c);
            }
        });
        foreach (i; 0 .. together.length)
        {
            const expected = model(cast(uint) i % width, cast(uint) i / width);
            assert(together[i] == expected && apart[i] == expected, text(i % width, " ", i / width));
        }
    }

/// Each stencil operation gives its own result at both ends of its range, where
/// clamping and wrapping differ (RHP7).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.stencilEnds." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k, deep: true);
        auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm));
        desc.depthStencilFormat = combined(k);
        auto pso = k.pso(desc);
        enum ubyte reference = 77;
        static immutable ubyte[3] starts = [0, 255, 5];
        // By operation, in their order.
        static immutable ubyte[8][3] after = [[0, 0, reference, 1, 0, 255, 1, 255],
            [255, 0, reference, 255, 254, 0, 0, 254], [5, 0, reference, 6, 4, 250, 6, 4]];
        foreach (i, start; starts)
        {
            const pixels = canvas.draws((c) {
                auto pass = canvas.pass;
                pass.depthStencil.stencilClear = start;
                beginRenderPass(c, pass);
                bindPso(c, pso);
                foreach (op; EnumMembers!StencilOp)
                {
                    setScissor(c, Scissor(op * 8, 0, 8, height));
                    const acts = StencilFace(CompareOp.always, StencilOp.keep, op, StencilOp.keep, reference);
                    setDepthStencil(c, state(k, DepthStencilDesc(stencilTest: true, front: acts, back: acts)));
                    draw(c, canvas.root([everything], [red], [0.5]), DrawDesc(3));
                    const sees = StencilFace(CompareOp.equal, reference: after[i][op]);
                    setDepthStencil(c, state(k, DepthStencilDesc(stencilTest: true, front: sees, back: sees)));
                    draw(c, canvas.root([everything], [green], [0.5]), DrawDesc(3));
                }
                endRenderPass(c);
            });
            foreach (op; EnumMembers!StencilOp)
                assert(pixels[op * 8 + 4] == packed(green), text(op, " of ", start));
        }
    }

// ---------------------------------------------------------------------------
// Oracle 30

/// Two targets blend apart, beside two that blend alike (RHB1, RHP5).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.independentBlend." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k), other = Canvas.make(k);
        const adds = ColorTargetDesc(Format.rgba8Unorm, blending(BlendFactor.one, BlendFactor.one));
        const replaces = ColorTargetDesc(Format.rgba8Unorm);
        foreach (apart; [false, true])
        {
            auto pso = k.pso(scenePso(adds, apart ? replaces : adds));
            const first = canvas.draws((c) {
                RenderPassDesc pass = { colors: [ColorAttachment(canvas.view, LoadOp.clear, StoreOp.store, green),
                    ColorAttachment(other.view, LoadOp.clear, StoreOp.store, green)] };
                beginRenderPass(c, pass);
                bindPso(c, pso);
                draw(c, canvas.root([everything], [red], [0.5]), DrawDesc(3));
                endRenderPass(c);
            });
            const second = k.read!uint(other.color, whole(width, height), width * height);
            foreach (i; 0 .. first.length)
                assert(first[i] == 0xff00_ffff && second[i] == (apart ? 0xff00_00ff : 0xff00_ffff));
        }
    }

/// An indirect draw of two draws both, told apart by their first instance
/// (RHC6, RHB1).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.indirectCountTwo." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k);
        auto pso = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm)));
        enum v = Viewport(0, 0, width, height);
        const ccw = ccwIn(v), cw = cwIn(v);
        foreach (indexed; [false, true])
        {
            const got = canvas.draws((c) {
                // The first triangle is nobody's.
                const root = canvas.root([everything, ccw, cw], [white, red, green], [0.5]);
                const plain = canvas.put([DrawIndirectArguments(3, 1, 0, 1), DrawIndirectArguments(3, 1, 0, 2)]);
                const arguments = canvas.put([DrawIndexedIndirectArguments(3, 1, 0, -7, 1),
                    DrawIndexedIndirectArguments(3, 1, 0, -7, 2)]);
                static immutable ushort[3] indices = [7, 8, 9];
                const narrow = canvas.put(indices[]);
                beginRenderPass(c, canvas.pass);
                bindPso(c, pso);
                if (indexed)
                    drawIndexedIndirect(c, root, narrow, IndexType.uint16, IndirectRange(arguments, 2));
                else
                    drawIndirect(c, root, IndirectRange(plain, 2));
                endRenderPass(c);
            });
            foreach (i, pixel; got)
            {
                const x = cast(uint) i % width, y = cast(uint) i / width;
                assert(pixel == (covers(ccw, v, x, y) ? 0xff00_00ff : covers(cw, v, x, y) ? 0xff00_ff00 : black),
                    text(indexed, " ", x, " ", y));
            }
        }
    }

// ---------------------------------------------------------------------------
// The rest of a raster PSO

/// Each blend factor on either side, each operation and the write mask, over
/// zeros and ones, which every step keeps exact (RHP5, RHP6).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.blendTable." ~ __traits(identifier, gpu))
    @system unittest
    {
        import std.algorithm.comparison : clamp, max, min;

        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k);
        alias F = BlendFactor;
        static immutable float[4] constants = [1, 0, 1, 0];

        static float factor(F f, size_t i, float[4] s, float[4] d)
        {
            with (F) final switch (f)
            {
            case zero: return 0;
            case one: return 1;
            case sourceColor: return s[i];
            case oneMinusSourceColor: return 1 - s[i];
            case destinationColor: return d[i];
            case oneMinusDestinationColor: return 1 - d[i];
            case sourceAlpha: return s[3];
            case oneMinusSourceAlpha: return 1 - s[3];
            case destinationAlpha: return d[3];
            case oneMinusDestinationAlpha: return 1 - d[3];
            case sourceAlphaSaturate: return i == 3 ? 1 : min(s[3], 1 - d[3]);
            case constantColor: return constants[i];
            case oneMinusConstantColor: return 1 - constants[i];
            case constantAlpha: return constants[3];
            case oneMinusConstantAlpha: return 1 - constants[3];
            }
        }

        static float joined(BlendComponent b, size_t i, float[4] s, float[4] d)
        {
            const x = s[i] * factor(b.source, i, s, d), y = d[i] * factor(b.destination, i, s, d);
            with (BlendOp) final switch (b.operation)
            {
            case add: return x + y;
            case subtract: return x - y;
            case reverseSubtract: return y - x;
            case minimum: return min(s[i], d[i]);
            case maximum: return max(s[i], d[i]);
            }
        }

        // The colour and the alpha differ, so that neither stands for the other.
        BlendState[] states;
        foreach (f; EnumMembers!F)
            states ~= [BlendState(true, BlendComponent(f, F.zero), BlendComponent(F.zero, f)),
                BlendState(true, BlendComponent(F.zero, f), BlendComponent(f, F.zero))];
        foreach (op; EnumMembers!BlendOp)
            states ~= [BlendState(true, BlendComponent(F.one, F.one, op), BlendComponent(F.one, F.zero)),
                BlendState(true, BlendComponent(F.one, F.zero), BlendComponent(F.one, F.one, op))];
        static immutable float[4][5] inputs = [[0, 0, 0, 0], [1, 1, 1, 1], [1, 0, 0, 1], [0, 1, 1, 0], [1, 1, 0, 0]];
        foreach (n, state; states)
        {
            const mask = cast(ubyte)(n % 7 == 6 ? 1 << n % 4 : 15);
            auto pso = k.pso(scenePso(ColorTargetDesc(Format.rgba8Unorm, state, mask)));
            const got = canvas.draws((c) {
                foreach (uint y, below; inputs)
                {
                    auto pass = canvas.pass(LoadOp.clear, below);
                    pass.offset = Uint32x2(0, y);
                    pass.extent = Uint32x2(inputs.length, 1);
                    beginRenderPass(c, pass);
                    bindPso(c, pso);
                    setBlendConstants(c, constants);
                    foreach (uint x, above; inputs)
                    {
                        setScissor(c, Scissor(x, y, 1, 1));
                        draw(c, canvas.root([everything], [above], [0.5]), DrawDesc(3));
                    }
                    endRenderPass(c);
                    settle(c); // the next pass is over the same subresources
                }
            });
            foreach (y, below; inputs)
                foreach (x, above; inputs)
                {
                    float[4] expected;
                    foreach (i, ref e; expected)
                        e = mask >> i & 1 ? clamp(joined(i == 3 ? state.alpha : state.color, i, above, below), 0, 1)
                            : below[i];
                    assert(got[y * width + x] == packed(expected), text(state, " ", mask, " ", above, " over ", below));
                }
        }
    }

/// A bias moves the depth that is tested and written: by a constant, by the
/// slope, and no further than its clamp (RHP5).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.depthBias." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto canvas = Canvas.make(k, deep: true);
        DepthStencilDesc desc = { depthTest: true, depthWrite: true, depthCompare: CompareOp.less };
        auto less = state(k, desc);
        Pso* biased(float constant, float clamp, float slope)
        {
            auto pso = scenePso(ColorTargetDesc(Format.rgba8Unorm));
            pso.depthStencilFormat = combined(k);
            pso.rasterization = RasterizationState(CullMode.none, constant, clamp, slope);
            return k.pso(pso);
        }

        auto plain = biased(0, 0, 0);
        /// Whether a plane at `after` lies before one at `first` drawn with `pso`.
        bool before(Pso* pso, SceneVertex[3] first, SceneVertex[3] after)
        {
            const got = canvas.draws((c) {
                beginRenderPass(c, canvas.pass);
                setDepthStencil(c, less);
                bindPso(c, pso);
                draw(c, canvas.rootOf(first[], red), DrawDesc(3));
                bindPso(c, plain);
                draw(c, canvas.rootOf(after[], green), DrawDesc(3));
                endRenderPass(c);
            });
            const middle = got[height / 2 * width + width / 2];
            assert(middle == 0xff00_00ff || middle == 0xff00_ff00);
            return middle == 0xff00_ff00;
        }

        static SceneVertex[3] plane(float a, float b)
        {
            SceneVertex[3] corners;
            foreach (i, ref corner; corners)
                corner = SceneVertex(Float4([everything[i][0], everything[i][1], i == 1 ? b : a, 1]), Float4([1, 1, 1, 1]));
            return corners;
        }

        const flat = plane(0.5, 0.5), tilted = plane(0.25, 0.75);
        assert(!before(plain, flat, flat) && !before(plain, tilted, tilted));
        assert(before(biased(64, 0, 0), flat, flat) && !before(biased(-64, 0, 0), flat, flat));
        assert(before(biased(0, 0, 2), tilted, tilted) && !before(biased(0, 0, -2), tilted, tilted));
        assert(!before(biased(0, 0, 2), flat, flat), "no slope, no bias");
        if (k.f.caps.depthBiasClamp)
        {
            // At a half a step is at most 2^-24, so this bias is a sixteenth, and
            // the clamp a hundredth.
            auto clamped = biased(-(1 << 20), -0.01, 0);
            assert(before(clamped, flat, plane(0.485, 0.485)) && !before(clamped, flat, plane(0.495, 0.495)));
            assert(!before(biased(-(1 << 20), 0, 0), flat, plane(0.485, 0.485)));
        }
    }

/// Five by three texels from rows 32 bytes apart go to an offset in a larger
/// texture, and come back with another pitch; the padding goes nowhere
/// (RHG10, RHC7).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.upload." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        TextureDesc desc = { extent: Uint32x3(9, 7, 1),
            usage: TextureUsage.transferSource | TextureUsage.transferDestination };
        auto t = k.texture(desc);
        k.fill(t, whole(9, 7), new uint[63]);
        enum uint padding = 0xdead_beef;
        uint[8 * 3] rows = padding;
        foreach (y; 0 .. 3)
            foreach (x; 0 .. 5)
                rows[y * 8 + x] = 0x0101_0101 * (y * 5 + x + 1);
        enum region = TextureRegion(offset: Uint32x3(2, 1, 0), extent: Uint32x3(5, 3, 1));
        k.fill(t, region, rows[], MemoryLayout(32));
        foreach (i, texel; k.read!uint(t, whole(9, 7), 63))
        {
            const x = i % 9, y = i / 9;
            const inside = x >= 2 && x < 7 && y >= 1 && y < 4;
            assert(texel == (inside ? rows[(y - 1) * 8 + x - 2] : 0), text(x, " ", y));
        }
        k.back.cpu[0 .. 24 * 3] = 0x5a;
        k.run((c) {
            settle(c);
            copyTextureToMemory(c, k.back.range(0, 24 * 3), t, region, MemoryLayout(24));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        });
        foreach (i, texel; cast(const(uint)[]) k.back.cpu[0 .. 24 * 3])
            assert(texel == (i % 6 < 5 ? rows[i / 6 * 8 + i % 6] : 0x5a5a_5a5a), text(i));
    }

/// The longest pitch there is, 2^31 - 4 bytes, where the GPU has a heap that
/// holds two such rows (RHC7). Nothing but the two texels is touched.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.longestRow." ~ __traits(identifier, gpu))
    @system unittest
    {
        import sparkles.test_runner.skip : skipTest;

        enum ulong pitch = (1UL << 31) - 4, bytes = pitch + 4;
        auto k = Kit.make(gpu);
        if (k.f.caps.maxHeapSize < bytes)
            skipTest(text("needs a heap of ", bytes, " bytes, and the largest is ", k.f.caps.maxHeapSize));
        auto far = createGpuHeap(k.device, bytes, MemoryType.gpuOnly);
        if (!far)
            skipTest("no room for 2 GiB now");
        k.atEnd({ destroyGpuHeap(far); });
        TextureDesc desc = { extent: Uint32x3(1, 2, 1), format: Format.rgba8Unorm,
            usage: TextureUsage.transferSource | TextureUsage.transferDestination };
        auto t = k.texture(desc);
        auto sent = cast(uint[]) k.upload.cpu[0 .. 8], got = cast(uint[]) k.back.cpu[0 .. 16];
        sent[0] = 0x1234_5678;
        sent[1] = 0x9abc_def0;
        k.run((c) {
            settle(c);
            copyMemory(c, far.range(0, 4), k.upload.range(0, 4));
            copyMemory(c, far.range(pitch, 4), k.upload.range(4, 4));
            settle(c);
            copyMemoryToTexture(c, t, whole(1, 2), far.range, MemoryLayout(pitch));
            settle(c);
            copyTextureToMemory(c, k.back.range(0, 8), t, whole(1, 2));
            // And back into other bytes than it came from.
            copyMemory(c, far.range(0, 4), k.upload.range(4, 4));
            copyMemory(c, far.range(pitch, 4), k.upload.range(0, 4));
            settle(c);
            copyTextureToMemory(c, far.range, t, whole(1, 2), MemoryLayout(pitch));
            settle(c);
            copyMemory(c, k.back.range(8, 4), far.range(0, 4));
            copyMemory(c, k.back.range(12, 4), far.range(pitch, 4));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        });
        assert(got == [sent[0], sent[1], sent[0], sent[1]], text(got));
    }

/// Rows one block closer than, at and one block past the longest pitch Metal's
/// copies take, 32,767 blocks, come back equal (RHC7, RHB19).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.longRows." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        foreach (compressed; [false, true])
        {
            const format = compressed ? Format.bc7Unorm : Format.rgba8Unorm;
            if (!(k.f.caps.formatUses(format) & FormatUse.copied))
                continue;
            const uint block = compressed ? 4 : 1, bytes = compressed ? 16 : 4, row = 3 * bytes;
            TextureDesc desc = { extent: Uint32x3(3 * block, 3 * block, 1), format: format,
                usage: TextureUsage.transferSource | TextureUsage.transferDestination };
            auto t = k.texture(desc);
            const region = whole(3 * block, 3 * block);
            foreach (ulong blocks; 32_766 .. 32_769)
            {
                const pitch = blocks * bytes, size = 2 * pitch + row;
                auto up = createGpuHeap(k.device, size), down = createGpuHeap(k.device, size, MemoryType.readback);
                assert(up && down, k.f.sink.last.idup);
                static ubyte at(size_t y, size_t x, ulong blocks) => cast(ubyte)(y * 100 + x + blocks);
                foreach (y; 0 .. 3)
                    foreach (x; 0 .. row)
                        up.cpu[y * pitch + x] = at(y, x, blocks);
                k.run((c) {
                    settle(c);
                    copyMemoryToTexture(c, t, region, up.range, MemoryLayout(pitch));
                    barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
                    copyTextureToMemory(c, down.range, t, region, MemoryLayout(pitch));
                    barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
                });
                foreach (y; 0 .. 3)
                    foreach (x; 0 .. row)
                        assert(down.cpu[y * pitch + x] == at(y, x, blocks), text(format, " ", blocks, " ", y, " ", x));
                destroyGpuHeap(up);
                destroyGpuHeap(down);
            }
        }
    }
