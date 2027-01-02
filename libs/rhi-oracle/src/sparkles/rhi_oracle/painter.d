/**
A minimal painter on `sparkles:rhi`, over its public API alone: the reference
canvas's quad records read through a root pointer, its atlas pages and images by
their slots, one instanced draw for each of its runs.

It waits for every frame, so what a frame replaced is destroyed after it and its
memory for uploads, records and roots starts anew with the next.
*/
module sparkles.rhi_oracle.painter;

import core.stdc.string : memcpy;

import std.algorithm.comparison : max, min;
import std.exception : enforce;

import sparkles.rhi;
import sparkles.rhi.oracle_roots_test : PainterRoot, QuadRecord;
import sparkles.rhi_oracle.frames;
import sparkles.ui_vulkan.painter : DrawRun;
import sparkles.ui_vulkan.recorder : TapTexture;
import sparkles.ui_vulkan.shading : Instance;
import sparkles.ui_vulkan.text_rendering : Loupe;

static assert(QuadRecord.sizeof == Instance.sizeof && Instance.box.offsetof == QuadRecord.box.offsetof
    && Instance.texRect.offsetof == QuadRecord.texRect.offsetof);

/// ditto
final class Painter
{
    private enum uint slots = 1024, placeholder = 0, nearest = 0, linear = 1;

    /// A texture in a heap of its own, and the slot that names it.
    private struct Held
    {
        TextureHeap heap;
        Texture* texture;
        uint slot;
        uint width, height;
        Format format;
    }

    private Device* device;
    private CommandPool* pool;
    private Timeline* timeline;
    private ulong last;
    private TextureDescriptorHeap* textures;
    private SamplerDescriptorHeap* samplers;
    private uint[] freeSlots;
    private Held[ulong] held; // by role and number
    private Held[] replaced; // by the frame being drawn
    private Pso*[Format] psos;
    private GpuHeap frameHeap, back;
    private ulong used; // of `frameHeap`
    private Held lens; // what the loupe shows, for one frame
    private Held target;
    private RenderView* view;

    /// On `device`, which outlives it.
    this(Device* device)
    {
        import std.algorithm.iteration : map;
        import std.array : array;
        import std.range : iota;

        this.device = device;
        pool = needed(createCommandPool(device), "a command pool");
        timeline = needed(createTimeline(device), "a timeline");
        textures = needed(createTextureDescriptorHeap(device, slots), "texture slots");
        samplers = needed(createSamplerDescriptorHeap(device, 2), "sampler slots");
        foreach (slot, filter; [nearest: Filter.nearest, linear: Filter.linear])
        {
            SamplerDesc desc = { minFilter: filter, magFilter: filter, mipFilter: Filter.nearest,
                addressU: AddressMode.clampToEdge, addressV: AddressMode.clampToEdge,
                addressW: AddressMode.clampToEdge };
            expect(writeSampler(samplers, slot, desc), "writeSampler");
        }
        freeSlots = iota(1, slots).map!(i => slots - i).array;
    }

    /// Destroys all it made.
    void destroy()
    {
        cast(void) waitIdle(device);
        foreach (ref h; held)
            release(h);
        foreach (ref h; replaced)
            release(h);
        if (lens.texture !is null)
            release(lens);
        dropTarget();
        destroyGpuHeap(frameHeap);
        foreach (pso; psos)
            destroyPso(pso);
        destroySamplerDescriptorHeap(samplers);
        destroyTextureDescriptorHeap(textures);
        destroyTimeline(timeline);
        destroyCommandPool(pool);
    }

    /// Draws `frame` and returns the drawn corner's texels as the target holds
    /// them, four bytes each, until the next frame.
    const(ubyte)[] draw(ref const Frame frame)
    {
        enforce(frame.view.turn == 0, "no recorded frame is turned");
        auto c = beginCommands(pool);
        ready(frame);
        if (target.texture is null || target.width != frame.width || target.height != frame.height
                || target.format != frame.format)
            makeTarget(c, frame);
        if (key(TapTexture.max, uint.max) !in held)
        {
            // What a run without a texture of some kind reads.
            static immutable ubyte[4] transparent = 0;
            Upload texel = { format: Format.rgba8Unorm, textureWidth: 1, textureHeight: 1, width: 1, height: 1,
                bytes: transparent[] };
            upload(c, texel, key(TapTexture.max, uint.max), placeholder);
        }
        foreach (ref u; frame.uploads)
            upload(c, u, key(u.which, u.index));
        const records = put(frame.records);
        auto roots = new PainterRoot[frame.runs.length];
        foreach (i, ref root; roots)
            root = rootOf(frame, frame.runs[i], records);
        const rootsAt = put(roots);
        barrier(c, Stage.transfer, Access.transferRead | Access.transferWrite, Stage.fragment | Stage.colorOutput,
            Access.shaderRead | Access.colorWrite);

        ColorAttachment[1] colors = [ColorAttachment(view: view, load: LoadOp.clear, clear: frame.clear)];
        RenderPassDesc pass = { colors: colors[] };
        beginRenderPass(c, pass);
        setViewport(c, Viewport(width: frame.drawnWidth, height: frame.drawnHeight));
        setTextureDescriptorHeap(c, textures);
        setSamplerDescriptorHeap(c, samplers);
        bindPso(c, psoFor(frame.format));
        foreach (i, ref run; frame.runs)
        {
            if (run.count == 0)
                continue;
            // An erasing run keeps of the target what its alpha leaves, and adds nothing.
            float[4] factor = run.erase ? 0 : 1;
            setBlendConstants(c, factor);
            setScissor(c, scissorOf(frame, run));
            DrawDesc quad = { vertexCount: 4, instanceCount: run.count, firstInstance: run.first };
            .draw(c, rootsAt + i * PainterRoot.sizeof, quad);
        }
        endRenderPass(c);
        barrier(c, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
        drawLoupe(c, frame);
        TextureRegion corner = { extent: Uint32x3(frame.drawnWidth, frame.drawnHeight, 1) };
        const bytes = ulong(frame.drawnWidth) * frame.drawnHeight * 4;
        copyTextureToMemory(c, back.range(0, bytes), target.texture, corner);
        barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        expect(endCommands(c), "endCommands");

        CommandBuffer*[1] buffers = [c];
        SubmitDesc desc = { commandBuffers: buffers[], completion: TimelinePoint(timeline, ++last) };
        expect(submit(device, desc), "submit");
        expect(waitTimeline(desc.completion), "waitTimeline");
        expect(resetCommandPool(pool), "resetCommandPool");
        foreach (ref h; replaced)
        {
            release(h);
            freeSlots ~= h.slot;
        }
        replaced.length = 0;
        if (lens.texture !is null)
            release(lens);
        lens = Held.init;
        return back.cpu[0 .. bytes];
    }

    private static ulong key(TapTexture which, uint index) => ulong(which) << 32 | index;

    /// Room for all a frame brings, each part at a multiple of 256.
    private void ready(ref const Frame frame)
    {
        static ulong room(ulong bytes) => (bytes + 255) / 256 * 256;

        ulong bytes = 256 + room(frame.records.length * Instance.sizeof)
            + room(frame.runs.length * PainterRoot.sizeof);
        foreach (ref u; frame.uploads)
            bytes += room(u.bytes.length);
        used = 0;
        if (frameHeap.size >= bytes)
            return;
        destroyGpuHeap(frameHeap); // the last frame is done
        frameHeap = createGpuHeap(device, bytes);
        expect(frameHeap.error, "createGpuHeap");
    }

    /// Copies `data` to the frame's memory, and returns where.
    private ulong put(scope const(void)[] data)
    {
        const at = used;
        used = (used + data.length + 255) / 256 * 256;
        memcpy(frameHeap.cpu + at, data.ptr, data.length);
        return frameHeap.address + at;
    }

    private Held make(CommandBuffer* c, uint width, uint height, Format format, TextureUsage usage)
    {
        TextureDesc desc = { extent: Uint32x3(width, height, 1), format: format, usage: usage };
        Held h = { width: width, height: height, format: format };
        h.heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        expect(h.heap.error, "createTextureHeap");
        h.texture = needed(createTexture(device, desc, h.heap, 0), "a texture");
        initializeTexture(c, h.texture);
        return h;
    }

    private static void release(ref Held h)
    {
        destroyTexture(h.texture);
        destroyTextureHeap(h.heap);
    }

    private void makeTarget(CommandBuffer* c, ref const Frame frame)
    {
        dropTarget();
        target = make(c, frame.width, frame.height, frame.format, TextureUsage.colorAttachment
            | TextureUsage.transferSource | TextureUsage.transferDestination);
        view = needed(createRenderView(target.texture), "a render view");
        back = createGpuHeap(device, ulong(frame.width) * frame.height * 4, MemoryType.readback);
        expect(back.error, "createGpuHeap");
    }

    private void dropTarget()
    {
        if (target.texture is null)
            return;
        destroyRenderView(view);
        release(target);
        destroyGpuHeap(back);
        target = Held.init;
    }

    /// Records the copy of `u`, first making its texture if it is new or
    /// replaced whole. The old one lives until the frame is done, since a copy
    /// recorded before may write it.
    private void upload(CommandBuffer* c, ref const Upload u, ulong at, uint slot = uint.max)
    {
        auto existing = at in held;
        if (existing is null || u.whole || existing.width != u.textureWidth || existing.height != u.textureHeight
                || existing.format != u.format)
        {
            auto made = make(c, u.textureWidth, u.textureHeight, u.format,
                TextureUsage.sampled | TextureUsage.transferDestination);
            if (slot == uint.max)
            {
                enforce(freeSlots.length, "no slot is free");
                slot = freeSlots[$ - 1];
                freeSlots = freeSlots[0 .. $ - 1];
            }
            made.slot = slot;
            expect(writeTextureDescriptor(textures, slot, made.texture), "writeTextureDescriptor");
            if (existing !is null)
                replaced ~= *existing;
            held[at] = made;
        }
        // After its initialization, and another copy to the same texels.
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
        TextureRegion region = { offset: Uint32x3(u.x, u.y, 0), extent: Uint32x3(u.width, u.height, 1) };
        copyMemoryToTexture(c, held[at].texture, region, GpuRange(put(u.bytes), u.bytes.length));
    }

    private PainterRoot rootOf(ref const Frame frame, ref const DrawRun run, ulong records)
    {
        // A run numbers its atlas pages and images from 1; 0 is none.
        uint slotOf(TapTexture which, uint number)
        {
            if (number == 0)
                return placeholder;
            auto h = key(which, which == TapTexture.image ? number : number - 1) in held;
            return h is null ? placeholder : h.slot;
        }

        PainterRoot root = { srgb: frame.view.srgb, turn: frame.view.turn,
            coverageTexture: slotOf(TapTexture.coveragePage, run.images.coveragePage),
            colourTexture: slotOf(TapTexture.colourPage, run.images.colourPage),
            imageTexture: slotOf(TapTexture.image, run.images.image),
            nearestSampler: nearest, linearSampler: linear };
        root.records.address = records;
        root.extent = [frame.view.extent.x, frame.view.extent.y];
        return root;
    }

    private static Scissor scissorOf(ref const Frame frame, ref const DrawRun run)
    {
        const s = run.scissor;
        const x = min(max(s.x, 0), frame.width), y = min(max(s.y, 0), frame.height);
        return Scissor(x, y, min(max(s.w, 0), frame.width - x), min(max(s.h, 0), frame.height - y));
    }

    private Pso* psoFor(Format format)
    {
        if (auto made = format in psos)
            return *made;
        BlendState blend = { enabled: true,
            color: BlendComponent(BlendFactor.constantColor, BlendFactor.oneMinusSourceAlpha),
            alpha: BlendComponent(BlendFactor.constantAlpha, BlendFactor.oneMinusSourceAlpha) };
        ColorTargetDesc[1] targets = [ColorTargetDesc(format, blend)];
        RasterPsoDesc desc = {
            vertex: ShaderStage(cast(const(ubyte)[]) import("painter.vert.spv"), "vertexMain"),
            fragment: ShaderStage(cast(const(ubyte)[]) import("painter.frag.spv"), "fragmentMain"),
            topology: Topology.triangleStrip, colorTargets: targets[] };
        return psos[format] = needed(createRasterPso(device, desc), "a PSO");
    }

    /// The loupe, as the canvas lays it out (`VulkanCanvas.recordLoupe`): whole
    /// source texels, each a block of the target, unless the two overlap.
    private void drawLoupe(CommandBuffer* c, ref const Frame frame)
    {
        const l = frame.loupe;
        if (!l.shown || l.scale < 1)
            return;
        const w = int(frame.width), h = int(frame.height);
        static int within(int v, int end) => min(max(v, 0), end);
        const sx = within(l.sourceX, w), sy = within(l.sourceY, h);
        const dx = within(l.x, w), dy = within(l.y, h);
        const columns = (within(l.x + (within(l.sourceX + l.sourceWidth, w) - sx) * l.scale, w) - dx) / l.scale;
        const rows = (within(l.y + (within(l.sourceY + l.sourceHeight, h) - sy) * l.scale, h) - dy) / l.scale;
        if (columns <= 0 || rows <= 0 || (sx < dx + columns * l.scale && dx < sx + columns
                && sy < dy + rows * l.scale && dy < sy + rows))
            return;
        TextureRegion from = { offset: Uint32x3(sx, sy, 0), extent: Uint32x3(columns, rows, 1) };
        TextureRegion to = { offset: Uint32x3(dx, dy, 0),
            extent: Uint32x3(columns * l.scale, rows * l.scale, 1) };
        // By way of a texture of its own: a blit's sides share no subresource (RHG11).
        lens = make(c, columns, rows, frame.format, TextureUsage.transferSource | TextureUsage.transferDestination);
        const TextureRegion whole = { extent: from.extent };
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
        copyTexture(c, lens.texture, whole, target.texture, from);
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
        blitTexture(c, target.texture, to, lens.texture, whole, Filter.nearest);
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
    }
}

private T* needed(T)(T* made, string what)
{
    enforce(made !is null, "the library made no " ~ what);
    return made;
}

private void expect(GpuError error, string what)
{
    import std.conv : text;

    enforce(error == GpuError.none, text(what, ": ", error));
}
