/**
The Vulkan canvas: the toolkit's drawing operations recorded into a command
buffer and a target image its host supplies (`UVK1`–`UVK4`).

$(LREF VulkanCanvas.beginFrame) opens a frame on a target; every canvas method
appends quad records through the batcher of `painter.d`; and
$(LREF VulkanCanvas.endFrame) records the frame: the uploads it needs and
their barriers, the target's transition into the attachment layout, one
rendering pass that clears to the ground colour and draws every record in
order, and the transition to the layout the host named. The host submits the
command buffer, waiting on the image's acquire semaphore at the
colour-attachment output stage and signalling the slot's fence, and presents.

What lives how long (`UVK26`): the pipelines, samplers and cached images live
on the device for as long as the canvas; framebuffers belong to a target and
are rebuilt when its format or extent changes, or when the host says its views
are gone. Instances and staged uploads live in the frame slot's arena
(`UVK28`), reused once the host begins that slot again — the host only does so
after the slot's fence has signalled. A resource released while a frame in
flight may still read it is destroyed once every such frame has completed
(`UVK31`).
*/
module sparkles.ui_vulkan.canvas;

import sparkles.base.expected : err, ok;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.term_color : RgbColor;
import sparkles.profiling.zones : cpuZone;
import sparkles.shaders : v2, v4, vec4;
import sparkles.shaders.layout : Rule, writeLayout;
import sparkles.ui.canvas : GlyphLine, GlyphRecord, isCanvas;
import sparkles.ui.effect : EffectImpl, EffectRegistry;
import sparkles.ui.geometry : Rect, Size;
import sparkles.ui.image : ImageHandle, ImageRegistry;
import sparkles.ui.style : TypeStep, Visual;
import sparkles.ui_vulkan.effect_chain : EffectChain;
import sparkles.ui_vulkan.frame_buffers : BufferSlice, FrameBuffers;
import sparkles.ui_vulkan.glyph_atlas : AtlasGlyph, AtlasOutcome, coverageKey, DirtyRegion, GlyphAtlas,
    GlyphKey, hasColourGlyphs;
import sparkles.ui_vulkan.raster_batch : RasterTile;
import sparkles.ui_vulkan.coverage_geometry : CoverageMode, CoverageWork;
import sparkles.ui_vulkan.painter;
import sparkles.ui_vulkan.prepared_runs : PreparedRuns;
import sparkles.ui_vulkan.recorder;
import sparkles.ui_vulkan.pipelines;
import sparkles.ui_vulkan.resources : GpuImage;
import sparkles.ui.pixel_geometry : ScissorBox;
import sparkles.ui_vulkan.shading : Binding, CanvasView, Instance, srgbToLinear;
import sparkles.ui_vulkan.text_rendering : Hinting, Loupe, TextRendering;
import sparkles.ui_vulkan.upload : hasTranslucentTexel, stagedTexelBytes, Texels, transition, Uploads;
import sparkles.font : axes, Colour, Face, Ppem, Tag, UserCoordinate;
import sparkles.font.cluster_shaping : ClusterDirection;
import sparkles.vulkan;

/// The space a canvas composites in (`UVK6`, `UVX6`).
enum BlendSpace : ubyte
{
    gamma,  /// premultiplied over, in the target's stored encoding
    linear, /// in linear light: not implemented, so creating a canvas with it fails
}

/// What a canvas is created with.
struct CanvasConfig
{
    BlendSpace blendSpace;           ///
    uint frameSlots = 2;             /// the host's frames in flight
    ulong frameArenaBytes = 1 << 20; /// each slot's first arena range
    ulong uploadBudget = 16 << 20;   /// bytes of image uploads per frame (`UVK29`)
    bool baselineShaders;           /// diagnostic: Vulkan 1.1 shaders on newer devices
    bool forceRenderPass;           /// diagnostic: use the render-pass path
    bool suppressPipelineFeedback;  /// diagnostic: omit creation-feedback structures
}

/// The image a frame is drawn into, as its host hands it over (`UVK3`).
struct CanvasTarget
{
    VkImage image;         ///
    VkImageView view;      /// a colour view of it
    VkFormat format;       ///
    VkExtent2D extent;     ///
    /// How the image was created: an imageless framebuffer names it.
    VkImageUsageFlags usage = VkImageUsageFlagBits.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    /// The layout it is in; `UNDEFINED` discards what it held.
    VkImageLayout initialLayout = VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED;
    /// The layout to leave it in.
    VkImageLayout finalLayout = VkImageLayout.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    /**
    Quarter turns clockwise the presentation engine gives the image on its
    way to the display, 0–3: a swapchain created with a rotated
    `preTransform` (a turned Android panel) keeps the panel's orientation
    and is drawn into pre-rotated (`UVK39`). Everything is still placed in
    display pixels; `extent` stays the image's.
    */
    uint turn;
    /**
    The image's alpha reaches the compositor (a swapchain composited
    premultiplied): the frame starts transparent rather than at the ground,
    and what is not drawn shows what lies behind the window (`UVK42`). The
    ground is still the background text is composited against.
    */
    bool transparent;
    /**
    The part of the image the frame fills, from its top-left corner, in
    image pixels; empty for all of it. An image larger than the window
    (a swapchain kept through a resize, its rest cropped away by the
    compositor) is drawn only where it shows (`UVK43`).
    */
    VkExtent2D drawn;
}

/// The part of `target` a frame fills: `drawn`, or the whole image.
VkExtent2D drawnExtent(in CanvasTarget target) @safe pure nothrow @nogc
    => target.drawn.width && target.drawn.height ? target.drawn : target.extent;

/// The display's size for `target`: its drawn extent, sides swapped by a
/// quarter or three-quarter turn (`UVK39`).
VkExtent2D displayExtent(in CanvasTarget target) @safe pure nothrow @nogc
{
    const e = drawnExtent(target);
    return target.turn % 2 ? VkExtent2D(e.height, e.width) : e;
}

/// Display rectangle `r` on a target turned `turn` quarter turns from a
/// display `w`×`h` pixels (`UVK39`).
ScissorBox turnedBox(in ScissorBox r, int w, int h, uint turn) @safe pure nothrow @nogc
{
    switch (turn % 4)
    {
        case 1: return ScissorBox(h - r.y - r.h, r.x, r.h, r.w);
        case 2: return ScissorBox(w - r.x - r.w, h - r.y - r.h, r.w, r.h);
        case 3: return ScissorBox(r.y, w - r.x - r.w, r.h, r.w);
        default: return r;
    }
}

///
@("ui_vulkan.canvas.turnedBox")
@safe pure nothrow @nogc unittest
{
    // A 10×4 box at (2, 3) on an 80×40 display, on the target of each turn.
    const r = ScissorBox(2, 3, 10, 4);
    assert(turnedBox(r, 80, 40, 0) == r);
    assert(turnedBox(r, 80, 40, 1) == ScissorBox(33, 2, 4, 10));
    assert(turnedBox(r, 80, 40, 2) == ScissorBox(68, 33, 10, 4));
    assert(turnedBox(r, 80, 40, 3) == ScissorBox(3, 68, 4, 10));
}

// The canvas's SPIR-V, generated by `shader-compile` before the build: SPIR-V
// 1.6 for a Vulkan 1.3 device, 1.3 for a 1.1 or 1.2 one.
private static immutable uint[] vertex13 = spirvWords(import(vertexEntry ~ ".vert.spv"));
private static immutable uint[] fragment13 = spirvWords(import(fragmentEntry ~ ".frag.spv"));
private static immutable uint[] vertex11 = spirvWords(import(vertexEntry ~ ".vk11.vert.spv"));
private static immutable uint[] fragment11 = spirvWords(import(fragmentEntry ~ ".vk11.frag.spv"));
private static immutable uint[] coverage13 = spirvWords(import("coverageFragment.frag.spv"));
private static immutable uint[] coverage11 = spirvWords(import("coverageFragment.vk11.frag.spv"));
private enum uint directCoverageFlag = 0x8000_0000;
static assert(vertex13[0] == spirvMagic && fragment13[0] == spirvMagic
    && vertex11[0] == spirvMagic && fragment11[0] == spirvMagic
    && coverage13[0] == spirvMagic && coverage11[0] == spirvMagic,
    "the canvas's SPIR-V is not little-endian SPIR-V — regenerate it");

/// How a canvas resolves the images its painter draws: through the canvas,
/// by a delegate, so the painter's type does not depend on the canvas's.
struct CanvasImages
{
    private ImageOutcome delegate(ImageHandle, out uint, out Size) @system resolve_;
    private GlyphOutcome delegate(in GlyphRequest, out GlyphQuad) @system glyph_;
    private const(TextMetrics)* metrics_;
    private GlyphOutcome delegate(in ClusterRequest, scope GlyphQuad[], out size_t) @system cluster_;
    private InterfaceStep delegate(int) @system step_;
    private bool delegate(int, bool, dchar) @system maps_;
    private GlyphOutcome delegate(uint, in GlyphRequest, out GlyphQuad) @system glyphId_;

    /// See `isImageSource`.
    ImageOutcome resolve(ImageHandle handle, out uint slot, out Size size) @system
        => resolve_(handle, slot, size);

    /// See `isGlyphSource`.
    GlyphOutcome resolveGlyph(in GlyphRequest r, out GlyphQuad quad) @system
        => glyph_ is null ? GlyphOutcome.noGlyph : glyph_(r, quad);

    /// ditto
    TextMetrics textMetrics() const @system => metrics_ is null ? TextMetrics.init : *metrics_;

    /// See `shapesClusters`.
    GlyphOutcome resolveCluster(in ClusterRequest r, scope GlyphQuad[] quads, out size_t count) @system
        => cluster_ is null ? GlyphOutcome.noGlyph : cluster_(r, quads, count);

    /// See `hasInterfaceFace`.
    InterfaceStep interfaceStep(int step) @system => step_ is null ? InterfaceStep.init : step_(step);

    /// ditto
    bool interfaceMaps(int step, bool bold, dchar cp) @system => maps_ !is null && maps_(step, bold, cp);

    /// See `drawsGlyphIds`.
    GlyphOutcome resolveGlyphId(uint glyph, in GlyphRequest r, out GlyphQuad quad) @system
        => glyphId_ is null ? GlyphOutcome.noGlyph : glyphId_(glyph, r, quad);
}

static assert(isGlyphSource!CanvasImages);
static assert(shapesClusters!CanvasImages);
static assert(hasInterfaceFace!CanvasImages);
static assert(drawsGlyphIds!CanvasImages);

// Whether the font library's shaping engine (HarfBuzz, its `engine`
// configuration) is linked: clusters are shaped where it is.
private enum bool canShape = __traits(compiles, { import sparkles.font.cluster_shaping : ClusterShaper; });

// Every canvas `create` makes, numbered from 1 (`VulkanCanvas.generation`).
private shared ulong canvasGenerations_;

/// A face text falls back to where the cell font has no glyph, at its own size
/// (`UVX12`): its bytes, which outlive the canvas or the next `cellFont`.
struct FallbackFace
{
    const(ubyte)[] bytes; ///
    Ppem ppem;            ///
    uint faceIndex;       /// collection member, rather than always member zero
    ulong contentHash;    /// optional precomputed identity
}

/**
The canvas. Create it with $(LREF create); it is address-pinned and not
copyable from then on. `B` is the device-memory backend, real or fake.
*/
struct VulkanCanvas(B)
{
    private static struct CachedImage
    {
        ImageHandle handle; // `ImageHandle.init`: a free entry
        uint generation;
        const(ImageRegistry)* registry;
        GpuImage image;
    }

    private static struct Retired
    {
        GpuImage image;
        VkFramebuffer framebuffer;
        ulong needed; // every frame up to this serial must have completed
    }

    private static struct TargetFramebuffer
    {
        VkImageView view; // null for an imageless one
        VkFormat format;
        VkExtent2D extent;
        VkFramebuffer framebuffer;
    }

    private static struct SlotPool
    {
        uint slot;
        VkDescriptorPool pool;
        uint used;
    }

    // A slot's descriptor set for one combination of bound images. It
    // outlives the frame: the next frame on the slot reuses it while no
    // image view it names was retired since it was written.
    private static struct FrameSet
    {
        BoundImages images;
        VkDescriptorSet set;
        ulong boundIn; // the serial of the last frame that bound it
    }

    private enum uint setsPerPool = 64;
    // Past this many sets on one slot its pools start over, so a scene that
    // keeps changing what it binds cannot grow them without bound.
    private enum uint setsPerSlotCap = 4 * setsPerPool;

    private DeviceCommands* device_;
    private DeviceMemory!B* memory_;
    private DeviceFacts facts_;
    private CanvasConfig config_;
    private const(ImageRegistry)* registry_;
    private const(EffectRegistry)* effectRegistry_;
    private EffectChain!B effects_;
    private bool effectsReady_;
    private float effectTime_ = 0;
    private Pipelines pipelines_;
    private FrameArena!B arena_;
    private FrameBuffers!B buffers_;
    private Uploads!B uploads_;
    private GpuImage placeholder_;
    private bool placeholderReady_, placeholderStaged_;
    private UniqueBuffer!CachedImage images_;
    private UniqueBuffer!Retired retired_;
    private UniqueBuffer!TargetFramebuffer framebuffers_;
    private UniqueBuffer!SlotPool pools_;
    // Per slot: the sets its frames wrote, so a lookup scans only its own.
    private UniqueBuffer!(UniqueBuffer!FrameSet) slotSets_;
    private UniqueBuffer!size_t slotBound_; // per slot: distinct sets its last frame bound
    // Bumped whenever an image view is retired: a set written before names
    // a view that may be gone, or whose handle a new view reuses.
    private ulong viewEpoch_;
    private UniqueBuffer!ulong slotEpoch_; // per slot: the epoch its sets were written in
    private UniqueBuffer!ulong inFlight_; // per slot: the serial in flight there, or 0
    private ulong serial_ = 1;
    private Painter!CanvasImages painter_;

    // How text is rendered, and the loupe drawn over the frame.
    private TextRendering textRendering_;
    private TextRendering specimenRendering_;
    private Loupe loupe_;

    // The cell font text draws in, and its glyphs (`UVK18`; interim, `UVX12`).
    private GlyphAtlas atlas_;
    private CellFace[FaceStyle.max + 1] faces_; // by `FaceStyle`; a missing style draws regular
    private CellFace[] fallbacks_; // tried in order where the styled face has no glyph
    private TextMetrics textMetrics_;
    private uint faceSerial_;
    private CellFace[FaceStyle.max + 1] specimenFaces_;
    private CellFace[] specimenFallbacks_;
    private TextMetrics specimenMetrics_;
    private FrameMetrics savedGrid_;
    private bool specimenActive_;
    private uint specimenFallbackGlyphs_;
    private uint specimenGridFallbacks_;
    // The interface face (`UVK20`): its regular and bold faces at each type
    // step, and each step's box and baseline.
    private CellFace[2][TypeStep.max + 1] interfaceFaces_;
    private InterfaceStep[TypeStep.max + 1] interfaceSteps_;
    // The interface face at free sizes (`interfaceSizeStep`): steps past the
    // type steps, each the regular face at an exact em, the least recently
    // asked for replaced first.
    private enum freeSizes = 64;
    private CellFace[freeSizes] freeFaces_;
    private InterfaceStep[freeSizes] freeSteps_;
    private int[freeSizes] freeSize64_;
    private uint[freeSizes] freeAsked_;
    private uint freeClock_;
    private enum firstFreeStep = TypeStep.max + 1;
    // Flow faces (`flowFace`): faces an application binds by handle, each at
    // a reference em, and their steps at exact ems (`flowSizeStep`), past
    // the free sizes, the least recently asked for replaced first. Both
    // tables are sized once, at the first binding, so pointers into them
    // hold.
    private static struct FlowBinding
    {
        CellFace face;
        UserCoordinate[maxFlowAxes] coordinates;
        size_t axes;
        // `face.contentHash` is the canvas's hash of every byte, not a
        // caller's identity: only such a hash names content wherever it is.
        bool wholeHash;
        // Handed out as a handle, which names this face from then on; a
        // paragraph's (`glyphRun`) gives its place up, least recently drawn
        // first, once every one is taken.
        bool handedOut;
        uint drawn; // by `flowClock_`
    }
    private static struct FlowStep
    {
        InterfaceStep step;
        int face = -1;
        int size64;
        uint asked;
    }
    private enum maxFlowAxes = 16;
    private enum maxFlowFaces = 64;
    private enum flowSizes = 64;
    private UniqueBuffer!FlowBinding flowFaces_;
    private size_t flowFaceCount_;
    private ulong shapingCalls_;
    private UniqueBuffer!CellFace flowStepFaces_;
    private FlowStep[flowSizes] flowSteps_;
    private uint flowClock_;
    private enum firstFlowStep = firstFreeStep + freeSizes;
    private UniqueBuffer!GpuImage[2] atlasImages_; // the coverage sheet's pages, the colour sheet's
    private UniqueBuffer!ulong[2] atlasGenerations_;
    private Pipelines coveragePipelines_;
    private bool coveragePipelinesReady_;
    private struct DirectGlyph
    {
        AtlasGlyph glyph;
        vec4 metadata;
    }
    private uint[GlyphKey] directGlyphs_;
    private UniqueBuffer!DirectGlyph directGlyphRecords_;
    private UniqueBuffer!vec4 geometryEdges_;
    private UniqueBuffer!GpuImage geometryImages_;
    // Shapers by face serial, made on demand (`ShaperSlot`).
    static if (canShape)
    {
        // Room for a page of flow faces besides the cell and interface
        // fonts; a slot is made only when its face is first shaped.
        private ShaperSlot[32] shapers_;
        // Sized to hold a screenful of distinct clusters: text-lab's two
        // specimen panels overflow 256, and then shape every cluster again
        // each frame (`shape` zone on 117 of 120 frames; 31 M instructions a
        // frame against 27 M at 512). An entry is ~3 KB, its glyphs inline.
        private PreparedRuns!512 preparedRuns_;
        // Interface runs, apart: a screen of labels must not evict the cell
        // font's shaped clusters, nor they its labels.
        private PreparedRuns!256 interfaceRuns_;
        // Flow runs, apart again: a page of words in several faces.
        private PreparedRuns!1024 flowRuns_;
        private bool preparingGlyphs_;
        private uint rasterWorkers_ = 2;
        private CoverageMode coverageMode_;
        private bool profileCoverage_;
    }

    private bool inFrame_, lost_;
    // A hinting change asked for mid-frame: the atlas starts over at the
    // next frame, not under the quads this one already recorded.
    private bool atlasStale_;
    // The frame's origin in the target: where pixel coordinates, the
    // loupe's among them, start.
    private int originX_, originY_;
    private CanvasTarget target_;
    private VkCommandBuffer commands_;
    private uint slot_;
    private RgbColor ground_;
    private ulong uploaded_;
    private ulong imageUploads_;
    private ulong descriptorWrites_, descriptorResets_;
    private VkResult frameError_ = VkResult.VK_SUCCESS;
    private ulong generation_;
    // The opt-in recorder (`SPARKLES_UI_VULKAN_RECORD`) and frame tap
    // (`frameTap`): null, and so free, unless asked for (RHI P2).
    private CanvasRecorder* recorder_;
    private FrameTap tap_;

    @disable this(this);

    /**
    This canvas's number among every canvas `create` has made in the
    process, from 1 (0: never created). A canvas made again in the same
    storage — a host recovering a lost device — is another number, so a
    caller holding its flow-face handles can tell they name nothing there.
    */
    ulong generation() const @safe pure nothrow @nogc => generation_;

    /**
    A canvas on `device`, its memory from `memory` (`UVK27`), both of which,
    with `registry`, must outlive it. Fails with `VK_ERROR_FEATURE_NOT_PRESENT`
    for a blend space other than `gamma` (`UVK6`) or a device below Vulkan 1.1,
    for which there is no shader profile (`UVK2`); otherwise with the driver's
    result, leaving nothing created.
    */
    static VkExpected!() create(out VulkanCanvas c, ref DeviceCommands device,
        ref DeviceMemory!B memory, DeviceFacts facts, in CanvasConfig config = CanvasConfig.init,
        const(ImageRegistry)* registry = null) @system
    {
        import core.atomic : atomicOp;

        if (config.blendSpace != BlendSpace.gamma || config.frameSlots == 0
            || facts.apiVersion < apiVersion11)
            return err!void(VkResult.VK_ERROR_FEATURE_NOT_PRESENT);
        c.generation_ = atomicOp!"+="(canvasGenerations_, 1);
        c.recorder_ = CanvasRecorder.fromEnvironment(c.generation_, config);
        c.device_ = &device;
        c.memory_ = &memory;
        c.facts_ = facts;
        if (config.forceRenderPass) c.facts_.dynamicRendering = false;
        c.facts_.suppressFeedback = config.suppressPipelineFeedback;
        c.config_ = config;
        c.registry_ = registry;
        c.painter_.images = CanvasImages(&c.resolveImage, &c.resolveGlyph, &c.textMetrics_, &c.resolveCluster,
            &c.interfaceStep, &c.interfaceMaps,
            &c.resolveGlyphId);
        foreach (_; 0 .. config.frameSlots)
            c.inFlight_.put(0);
        auto made = c.createAll();
        if (made.hasError)
            c.destroy();
        return made;
    }

    private VkExpected!() createAll() @system
    {
        auto made = Pipelines.create(pipelines_, *device_, facts_,
            modernShaders ? vertex13 : vertex11, modernShaders ? fragment13 : fragment11);
        if (made.hasError)
            return made;
        // Instances, staged uploads, and the effect passes' uniform blocks.
        enum usage = VkBufferUsageFlagBits.VK_BUFFER_USAGE_VERTEX_BUFFER_BIT
            | VkBufferUsageFlagBits.VK_BUFFER_USAGE_TRANSFER_SRC_BIT
            | VkBufferUsageFlagBits.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        // What a buffer over the arena's ranges needs of their memory — the
        // types it can live in, its alignment, its rounded size — asked of
        // one such buffer before any memory is chosen: Adreno's refuse the
        // host-visible memory a desktop driver accepts (`UVK28`).
        VkMemoryRequirements needs;
        {
            auto info = vkInfo(VkBufferCreateInfo(size: config_.frameArenaBytes, usage: usage,
                sharingMode: VkSharingMode.VK_SHARING_MODE_EXCLUSIVE));
            VkBuffer probe;
            auto r = device_.createBuffer(device_.device, &info, null, &probe);
            if (r < 0)
                return err!void(r);
            device_.getBufferMemoryRequirements(device_.device, probe, &needs);
            device_.destroyBuffer(device_.device, probe, null);
        }
        made = FrameArena!B.create(arena_, *memory_, config_.frameSlots, needs.size,
            typeBits: needs.memoryTypeBits, alignment: needs.alignment);
        if (made.hasError)
            return made;
        made = FrameBuffers!B.create(buffers_, *device_, arena_, config_.frameSlots, usage);
        if (made.hasError)
            return made;
        uploads_ = Uploads!B(buffers_, *memory_);
        // The effect backend runs on the dynamic-rendering path only; without
        // it every bracket paints unaffected (`UVK15`).
        if (facts_.dynamicRendering)
        {
            made = EffectChain!B.create(effects_, *device_, *memory_, facts_, modernShaders,
                // The chain's scratch images are its own sets' business: no
                // canvas set names one, so retiring one keeps them.
                (ref GpuImage image) @system { retire(image, namedBySets: false); });
            if (made.hasError)
                return made;
            effectsReady_ = true;
        }
        // What an unbound image reads: one transparent texel.
        return GpuImage.create(placeholder_, *device_, *memory_, VkFormat.VK_FORMAT_R8G8B8A8_UNORM,
            VkExtent2D(1, 1), VkImageUsageFlagBits.VK_IMAGE_USAGE_SAMPLED_BIT
            | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
    }

    /**
    Opens a frame (`UVK3`): `commands` is recording, `slot`'s previous frame
    has completed, and the frame is drawn into `target`, cleared to `ground`,
    with cells mapped to pixels by `metrics`.
    */
    void beginFrame(CanvasTarget target, VkCommandBuffer commands, uint slot,
        in FrameMetrics metrics, RgbColor ground) @system
    in (!inFrame_, "a frame is already open")
    in (slot < config_.frameSlots, "no such frame slot")
    {
        // What each image the canvas holds a texture for resolves to now,
        // which `evictGone` acts on: recorded before the frame, so a replay
        // evicts what this frame does.
        if (recorder_ !is null)
            foreach (ref e; images_[])
                if (e.handle.valid && e.registry !is null)
                    recorder_.image(e.registry, e.handle.index, e.handle.generation,
                        e.registry.lookup(e.handle));
        if (recorder_ !is null)
            recorder_.beginFrame(FrameRecord(format: target.format, extent: target.extent,
                usage: target.usage, initialLayout: target.initialLayout,
                finalLayout: target.finalLayout, turn: target.turn, transparent: target.transparent,
                drawn: target.drawn, slot: slot, metrics: metrics, ground: ground), ambient());
        inFrame_ = true;
        frameError_ = VkResult.VK_SUCCESS;
        uploaded_ = 0;
        target_ = target;
        commands_ = commands;
        slot_ = slot;
        ground_ = ground;
        originX_ = metrics.originX;
        originY_ = metrics.originY;
        specimenFallbackGlyphs_ = specimenGridFallbacks_ = 0;
        directGlyphs_ = null;
        directGlyphRecords_.clear(false);
        geometryEdges_.clear(false);

        // The host reuses a slot only after its fence has signalled.
        inFlight_[][slot] = 0;
        destroyRetired();
        evictGone();
        // A full atlas, or one a hinting change made stale, starts over:
        // what this frame draws rasterizes again.
        if (atlas_.overflowed || atlasStale_)
            atlas_.reset();
        atlas_.beginFrame();
        atlasStale_ = false;
        buffers_.reset(slot);
        if (effectsReady_)
            effects_.beginFrame(slot);
        retireFramebuffersNotFor(target);

        if (!placeholderReady_ && !lost_)
        {
            static immutable ubyte[4] transparent = 0;
            auto staged = uploads_.stage(slot, placeholder_.handle,
                VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED, transparent[], 4, VkOffset2D(0, 0),
                VkExtent2D(1, 1));
            if (staged.hasError)
                frameError_ = staged.error;
            placeholderStaged_ = !staged.hasError;
        }

        painter_.textRendering = textRendering_;
        const display = displayExtent(target);
        painter_.begin(Size(display.width, display.height), metrics);
        if (isSrgb(target.format))
            painter_.report.count(Degradation.srgbBlending);
    }

    /**
    Records the frame into the command buffer (`UVK4`) and returns its
    degradation report (`UVK16`). On exhausted device memory the frame is
    abandoned — nothing it recorded may be submitted — the caches are released
    (`UVK34`), and the error is `VK_ERROR_OUT_OF_DEVICE_MEMORY`. After a lost
    device every frame fails with `VK_ERROR_DEVICE_LOST` (`UVK33`).
    */
    VkExpected!FrameReport endFrame() @system
    in (inFrame_, "no frame is open")
    {
        inFrame_ = false;
        if (recorder_ !is null)
            recorder_.endFrame();
        if (lost_)
            return err!FrameReport(VkResult.VK_ERROR_DEVICE_LOST);
        if (frameError_ != VkResult.VK_SUCCESS)
            return fail!FrameReport(frameError_);

        // Everything that can fail, before anything is recorded.
        auto format = pipelines_.forFormat(*device_, target_.format);
        if (format.hasError)
            return fail!FrameReport(format.error);
        VkFramebuffer framebuffer;
        if (!facts_.dynamicRendering)
        {
            const r = framebufferFor(format.value.renderPass, framebuffer);
            if (r < 0)
                return fail!FrameReport(r);
        }
        const instances = painter_.instances;
        BufferSlice vertices;
        if (instances.length)
        {
            const bytes = instances.length * Instance.sizeof;
            auto slice = buffers_.allocate(slot_, bytes, 16);
            if (slice.hasError)
                return fail!FrameReport(slice.error);
            vertices = slice.value;
            vertices.host[0 .. bytes] = (cast(const(ubyte)*) instances.ptr)[0 .. bytes];
            auto flushed = memory_.flush(vertices.region);
            if (flushed.hasError)
                return fail!FrameReport(flushed.error);
        }
        // The atlas's pages on the device, and what was rasterized into them
        // this frame, staged before the draws that read it.
        {
            auto zone = cpuZone!"atlas-upload"; // `PRF22`
            const r = stageAtlas();
            if (r < 0)
                return fail!FrameReport(r);
        }
        UniqueBuffer!VkDescriptorSet sets;
        {
            const r = stageGeometry();
            if (r < 0) return fail!FrameReport(r);
        }
        // Every retire this frame causes happened above; the slot's fence
        // has signalled, so its sets are free to rewrite or drop.
        keepOrResetSlotSets();
        foreach (ref run; painter_.runs)
        {
            VkDescriptorSet set;
            const r = setFor(run.images, set);
            if (r < 0)
                return fail!FrameReport(r);
            sets.put(set);
        }

        if (tap_ !is null)
        {
            const display = displayExtent(target_);
            tap_.frame(LoweredFrame(format: target_.format, extent: target_.extent,
                drawn: drawnExtent(target_), turn: target_.turn, transparent: target_.transparent,
                ground: ground_, view: CanvasView(extent: v2(display.width, display.height),
                    srgb: isSrgb(target_.format) ? 1 : 0, turn: target_.turn % 4),
                instances: instances, runs: painter_.runs, brackets: painter_.brackets,
                report: painter_.report, directCoverageFlag: directCoverageFlag));
        }

        // The uploads and their barriers, then the target into the
        // attachment layout, after whatever wrote it last (`UVK4`, `UVK30`).
        uploads_.record(*device_, commands_);
        transition(*device_, commands_, target_.image, target_.initialLayout,
            VkImageLayout.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            VkPipelineStageFlagBits.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0,
            VkPipelineStageFlagBits.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            VkAccessFlagBits.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);

        const drawn = drawnExtent(target_);
        ubyte[canvasViewBytes] push;
        const display = displayExtent(target_);
        writeLayout!(CanvasView, Rule.std430)(CanvasView(
            extent: v2(display.width, display.height),
            srgb: isSrgb(target_.format) ? 1 : 0, turn: target_.turn % 4), push[]);

        // The runs `[lo, hi)`, in a pass already begun: the pipeline, the
        // view and the records bound first, so a pass resumed after an
        // effect starts from nothing.
        void drawRuns(size_t lo, size_t hi)
        {
            if (lo >= hi)
                return;
            device_.cmdBindPipeline(commands_, VkPipelineBindPoint.VK_PIPELINE_BIND_POINT_GRAPHICS,
                format.value.pipeline);
            auto viewport = VkViewport(x: 0, y: 0, width: drawn.width, height: drawn.height,
                minDepth: 0, maxDepth: 1);
            device_.cmdSetViewport(commands_, 0, 1, &viewport);
            device_.cmdPushConstants(commands_, pipelines_.layout, canvasViewStages, 0, push.length,
                push.ptr);
            if (instances.length)
            {
                auto buffer = vertices.buffer;
                auto offset = vertices.offset;
                device_.cmdBindVertexBuffers(commands_, 0, 1, &buffer, &offset);
            }
            // The source is weighed by the blend constants: one paints, as
            // premultiplied source over destination (`UVK6`); zero erases
            // (`UVK41`). Set only where a run changes it.
            bool erasing = true;
            bool directBound;
            foreach (i; lo .. hi)
            {
                const run = painter_.runs[i];
                const direct = (run.images.coveragePage & directCoverageFlag) != 0;
                if (direct != directBound)
                {
                    auto pipeline = direct ? coveragePipelines_.forFormat(*device_, target_.format).value.pipeline
                        : format.value.pipeline;
                    device_.cmdBindPipeline(commands_, VkPipelineBindPoint.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
                    if (direct)
                        device_.cmdPushConstants(commands_, coveragePipelines_.layout, canvasViewStages,
                            0, push.length, push.ptr);
                    directBound = direct;
                }
                if (i == lo || run.erase != erasing)
                {
                    erasing = run.erase;
                    const float[4] weights = erasing ? [0.0f, 0, 0, 0] : [1.0f, 1, 1, 1];
                    device_.cmdSetBlendConstants(commands_, weights.ptr);
                }
                const box = turnedBox(run.scissor, int(display.width), int(display.height), target_.turn);
                auto scissor = VkRect2D(VkOffset2D(box.x, box.y), VkExtent2D(box.w, box.h));
                device_.cmdSetScissor(commands_, 0, 1, &scissor);
                auto set = sets[][i];
                device_.cmdBindDescriptorSets(commands_,
                    VkPipelineBindPoint.VK_PIPELINE_BIND_POINT_GRAPHICS,
                    direct ? coveragePipelines_.layout : pipelines_.layout, 0, 1,
                    &set, 0, null);
                device_.cmdDraw(commands_, 4, run.count, 0, run.first);
            }
        }

        // The effect brackets (`UVK15`, `EFX11`). Each one an effect can run
        // over is drawn into the chain's scratch image for its nesting level
        // instead, its own nested brackets composited there the same way,
        // then its passes run and the last composites onto what it is
        // nested in — the target, or its parent's scratch image — whose pass
        // resumes after it. The rest — no artifact for this device, a device
        // without dynamic rendering, a turned or sRGB target the passes were
        // not written for — draw where they are, nested brackets running
        // there, and count.
        const canRun = effectsReady_ && effectRegistry_ !is null && facts_.dynamicRendering
            && target_.turn % 4 == 0 && !isSrgb(target_.format);
        const brackets = painter_.brackets;

        // The runs `[lo, hi)` and the brackets `[bi, bEnd)` among them, into
        // the pass in progress on `view` (of `image`) at nesting `level`.
        // That pass is open again on success, and ended on failure.
        VkResult drawSpan(size_t lo, size_t hi, size_t bi, size_t bEnd, uint level,
            VkImage image, VkImageView view)
        {
            size_t next = lo;
            while (bi < bEnd)
            {
                const bracket = brackets[bi];
                const(EffectImpl)* impl;
                const record = effectRegistry_ is null ? null : effectRegistry_.lookup(bracket.id);
                if (canRun && bracket.rect.w > 0 && bracket.rect.h > 0)
                    impl = effects_.prepare(record, target_.format);
                if (impl is null)
                {
                    painter_.report.count(Degradation.effect);
                    ++bi; // what it brackets, nested brackets included, runs here
                    continue;
                }
                auto scratch = effects_.scratch(level, target_.format, drawn);
                if (scratch.hasError)
                {
                    endPass();
                    return scratch.error;
                }
                auto scratchImage = scratch.value.handle;
                auto scratchView = scratch.value.view;
                drawRuns(next, bracket.firstRun);
                endPass();
                with (VkPipelineStageFlagBits)
                    transition(*device_, commands_, scratchImage,
                        VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED,
                        VkImageLayout.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                        VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0,
                        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                        VkAccessFlagBits.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);
                beginRenderingOn(scratchView, drawn, clear: true);
                auto r = drawSpan(bracket.firstRun, bracket.endRun, bi + 1, bracket.endBracket,
                    level + 1, scratchImage, scratchView);
                if (r < 0)
                    return r;
                endPass();
                r = effects_.record(commands_, slot_, record, impl, buffers_, bracket.rect,
                    bracket.cells, image, view, target_.format, drawn, effectTime_, level);
                if (r < 0)
                    return r;
                beginRenderingOn(view, drawn, clear: false);
                next = bracket.endRun;
                bi = bracket.endBracket;
            }
            drawRuns(next, hi);
            return VkResult.VK_SUCCESS;
        }

        beginPass(format.value.renderPass, framebuffer);
        const drew = drawSpan(0, painter_.runs.length, 0, brackets.length, 0,
            target_.image, target_.view);
        if (drew < 0)
            return fail!FrameReport(drew);
        endPass();

        auto layout = VkImageLayout.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        VkPipelineStageFlags written = VkPipelineStageFlagBits.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        VkAccessFlags writes = VkAccessFlagBits.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
        recordLoupe(layout, written, writes);
        if (target_.finalLayout != layout)
        {
            VkPipelineStageFlags stage;
            VkAccessFlags access;
            readersOf(target_.finalLayout, stage, access);
            transition(*device_, commands_, target_.image, layout, target_.finalLayout, written, writes,
                stage, access);
        }

        if (placeholderStaged_)
            placeholderReady_ = true;
        inFlight_[][slot_] = serial_++;
        return ok!VkResult(painter_.report);
    }

    /**
    Releases every cached image no frame being recorded references, each
    destroyed once the frames in flight that read it have completed
    (`UVK31`, `UVK32`). For the host to call on memory pressure.
    */
    void releaseCaches() @system
    {
        mixin(recordOwn!("releaseCaches", 0));
        static if (canShape)
        {
            preparedRuns_.clear();
            interfaceRuns_.clear();
            flowRuns_.clear();
        }
        foreach (i, ref e; images_[])
        {
            if (!e.handle.valid)
                continue;
            if (inFrame_ && boundThisFrame(cast(uint) i + 1))
                continue;
            retire(e.image);
            e = CachedImage.init;
        }
        // The glyph atlas too, between frames: its glyphs rasterize again as
        // they are drawn.
        if (!inFrame_)
        {
            foreach (ref image; geometryImages_[]) retire(image);
            geometryImages_.clear();
            foreach (ref sheet; atlasImages_)
            {
                foreach (ref page; sheet[])
                    retire(page);
                sheet.clear();
            }
            foreach (ref generations; atlasGenerations_) generations.clear();
            atlas_.reset();
        }
    }

    /**
    Binds the cell font text draws in (`UVK18`; interim, `UVX12`): its faces
    by `FaceStyle` — the regular one required, a missing style drawing in it —
    each `faces[s]`'s bytes outliving the canvas or the next call, at `ppem`
    pixels per em, placed in a cell by `metrics`. `fallbacks` are tried in order
    for a codepoint the styled face lacks, each at its own size; one with
    colour glyphs is tried first for a cluster that presents as an emoji. False,
    with text drawing nothing, when the regular face cannot be opened.
    */
    bool cellFont(const(ubyte)[][FaceStyle.max + 1] faces, Ppem ppem, in TextMetrics metrics,
        in FallbackFace[] fallbacks = null, uint faceIndex = 0,
        scope const(UserCoordinate)[] coordinates = null, scope const(uint)[] styleIndices = null) @system
    {
        mixin(recordOwn!("cellFont", 0));
        textMetrics_ = TextMetrics.init;
        // Prune before returning, while replaced bytes still live. Shapers
        // whose exact borrowed storage remains bound retain their workspace.
        scope (exit) pruneShapers();
        // A face's glyphs keep their atlas entries across a size change;
        // other bytes are another face. Identity is the bytes' content,
        // not their address: the caller's bytes may die after this call
        // and a different face be allocated where they lay, which a
        // pointer would call the same face. The replaced bytes live until
        // this call returns, so a match at other storage is compared.
        uint serialOf(in CellFace face, in CellFace was)
            => face.sameBytes(was) && face.face.index == was.face.index
                ? was.serial : ++faceSerial_;
        CellFace[] opened;
        foreach (fb; fallbacks)
        {
            CellFace* previous;
            foreach (ref old; fallbacks_)
                if (old.bytes.ptr == fb.bytes.ptr && old.bytes.length == fb.bytes.length)
                {
                    previous = &old;
                    break;
                }
            auto face = CellFace.open(fb.bytes, fb.ppem, fb.faceIndex, null, previous, fb.contentHash);
            if (!face.bytes.length)
                continue;
            CellFace was;
            foreach (ref old; fallbacks_)
                if (face.sameBytes(old) && old.face.index == face.face.index)
                    was = old;
            face.serial = serialOf(face, was);
            opened ~= face;
        }
        fallbacks_ = opened;
        foreach (style, bytes; faces)
        {
            const index = style == FaceStyle.regular ? faceIndex
                : style - 1 < styleIndices.length ? styleIndices[style - 1] : 0;
            auto bound = CellFace.open(bytes, ppem, index,
                coordinates, &faces_[style]);
            if (!bound.bytes.length && style == FaceStyle.regular)
            {
                faces_[] = CellFace.init;
                return false;
            }
            bound.serial = serialOf(bound, faces_[style]);
            faces_[style] = bound;
        }
        textMetrics_ = metrics;
        textMetrics_.present = true;
        return true;
    }

    /// ditto, the regular face alone at a whole number of pixels per em
    bool cellFont(const(ubyte)[] regular, uint ppem, in TextMetrics metrics) @system
    {
        mixin(recordOwn!("cellFont", 1));
        const(ubyte)[][FaceStyle.max + 1] faces;
        faces[FaceStyle.regular] = regular;
        const em = Ppem.fromInteger(ppem);
        return em.hasValue && cellFont(faces, em.value, metrics);
    }

    /**
    Binds the interface face (`UVK20`, design-system `GLY10`): `regular` and,
    where the family has one, `bold`, each's bytes outliving the canvas or the
    next call, drawn at each type step `stepPx[step]` pixels from ascender to
    descender — the rule the cell font's size names its line by. Interface
    runs (`FontRole.ui`, `FontRole.body`) then draw in it, by its advances,
    shaped by the font library's engine. An empty `regular` unbinds it. False,
    with interface runs back in the cell font, when the regular face cannot be
    opened or no engine is linked to shape it.

    Without a `bold` file a variable `regular` with a weight axis draws bold
    runs at its `wght` 700 instance (or the axis's heaviest, if lighter) —
    shaped and advanced at that weight, its glyphs their own atlas entries —
    as the desktop's variable faces (Adwaita Sans, Android's Roboto) ship
    one file for every weight. A static face without a bold file draws bold
    as a doubled stroke.
    */
    bool interfaceFont(const(ubyte)[] regular, const(ubyte)[] bold,
        in int[TypeStep.max + 1] stepPx) @system
    {
        mixin(recordOwn!("interfaceFont", 0));
        import sparkles.font : hhea, openFace;

        // Prune before returning, while replaced bytes still live.
        scope (exit) pruneShapers();
        CellFace[2][TypeStep.max + 1] opened;
        InterfaceStep[TypeStep.max + 1] steps;
        scope (exit)
        {
            interfaceFaces_ = opened;
            interfaceSteps_ = steps;
            // Free sizes are of the face just replaced.
            freeFaces_ = typeof(freeFaces_).init;
            freeSteps_ = typeof(freeSteps_).init;
        }
        static if (!canShape)
            return false;
        else
        {
            const(ubyte)[][2] files = [regular, bold];
            // Bold on the regular face's weight axis, where it has no file.
            UserCoordinate[1] weight;
            const(UserCoordinate)[] styleCoordinates(size_t style)
                => style == 1 && !bold.length && regular.length ? weight[] : null;
            if (!bold.length && regular.length)
            {
                auto variable = openFace(regular);
                if (variable.hasValue && boldOnWeightAxis(variable.value, weight[0]))
                    files[1] = regular;
            }
            foreach (style, bytes; files)
            {
                auto parsed = bytes.length ? openFace(bytes) : typeof(openFace(bytes)).init;
                if (!bytes.length || parsed.hasError)
                {
                    if (style == 0)
                        return false;
                    continue;
                }
                const hh = hhea(parsed.value);
                const span = hh.hasValue ? long(hh.value.ascender) - hh.value.descender : 0;
                if (span <= 0)
                {
                    if (style == 0)
                        return false;
                    continue;
                }
                foreach (step, px; stepPx)
                {
                    const size = px < 1 ? 1 : px;
                    // The em whose ascender-to-descender span is `size` pixels.
                    const em = scaledPpem(Ppem.fromInteger(size).value, parsed.value.unitsPerEm,
                        cast(ulong) span);
                    // The first step parses the face; the others share it.
                    auto previous = step == 0 ? &interfaceFaces_[0][style] : &opened[0][style];
                    auto face = em.hasValue ? CellFace.open(bytes, em.value, 0,
                        styleCoordinates(style), previous) : CellFace.init;
                    if (!face.bytes.length)
                    {
                        if (style == 0)
                        {
                            opened = typeof(opened).init;
                            steps = typeof(steps).init;
                            return false;
                        }
                        // A bold face is all steps' or none's.
                        foreach (ref o; opened)
                            o[1] = CellFace.init;
                        break;
                    }
                    // A face's glyphs keep their atlas entries across a
                    // rebinding at another size; other content is another face.
                    const was = interfaceFaces_[0][style];
                    face.serial = step > 0 ? opened[0][style].serial
                        : face.sameBytes(was) ? was.serial : ++faceSerial_;
                    opened[step][style] = face;
                    if (style == 0)
                        steps[step] = InterfaceStep(true, size,
                            cast(int)((long(hh.value.ascender) * size + span / 2) / span));
                }
            }
            foreach (step, ref s; steps)
                s.bold = opened[step][1].bytes.length != 0;
            return true;
        }
    }

    /// The interface face at type step `step` (`UVK20`); not `present` where
    /// none is bound.
    InterfaceStep interfaceStep(int step) const @safe pure nothrow @nogc
        => step >= 0 && step < interfaceSteps_.length ? interfaceSteps_[step]
            : step >= firstFreeStep && step < firstFreeStep + freeSizes ? freeSteps_[step - firstFreeStep]
            : step >= firstFlowStep && step < firstFlowStep + flowSizes ? flowSteps_[step - firstFlowStep].step
            : InterfaceStep.init;

    /**
    A step that draws the interface face's regular style at exactly
    `size64` / 64 pixels per em — not a type step's ascender-to-descender
    rule — for a painter that lays proportional text out at free sizes (a
    layout prototype's fluid type). It is a step wherever a type step is:
    `interfaceWidthPx` measures with it and `interfaceTextPx` draws with it,
    through the same shaping, so what was measured is what is drawn. Bold
    at such a step is the regular face doubled. The canvas keeps
    `freeSizes` of them and replaces the least recently asked for; a step
    returned earlier may then name another size, so ask each frame. -1
    where no interface face is bound.
    */
    int interfaceSizeStep(int size64) @system
    {
        mixin(recordOwn!("interfaceSizeStep", 0));
        static if (!canShape)
            return -1;
        else
        {
            import sparkles.base.text.layout_units : I128, Rational, U128;
            import sparkles.font : hhea;

            auto base = &interfaceFaces_[0][0];
            if (size64 <= 0 || !interfaceSteps_[0].present || !base.bytes.length)
                return -1;
            ++freeClock_;
            size_t victim;
            foreach (i; 0 .. freeSizes)
            {
                if (freeSteps_[i].present && freeSize64_[i] == size64)
                {
                    freeAsked_[i] = freeClock_;
                    return cast(int) (firstFreeStep + i);
                }
                if (!freeSteps_[victim].present)
                    continue;
                if (!freeSteps_[i].present || freeAsked_[i] < freeAsked_[victim])
                    victim = i;
            }
            const em = Ppem.fromRational(Rational(I128(U128(cast(ulong) size64, 0)), U128(64, 0)));
            if (!em.hasValue)
                return -1;
            auto face = CellFace.open(base.bytes, em.value, base.face.index, null, base, base.contentHash);
            const hh = hhea(face.face);
            if (!face.bytes.length || !hh.hasValue)
                return -1;
            face.serial = base.serial; // the same glyphs, at another em: their atlas entries are keyed by it
            const upem = double(face.face.unitsPerEm) * 64;
            const ascent = long(hh.value.ascender) * size64 / upem;
            const span = (long(hh.value.ascender) - hh.value.descender) * size64 / upem;
            freeFaces_[victim] = face;
            freeSteps_[victim] = InterfaceStep(true, cast(int) (span + 0.5), cast(int) (ascent + 0.5), false);
            freeSize64_[victim] = size64;
            freeAsked_[victim] = freeClock_;
            pruneShapers();
            return cast(int) (firstFreeStep + victim);
        }
    }

    /**
    The interface face's `hhea` ascender, descender (positive, below the
    baseline) and line gap at `size64` / 64 px per em, in 1/64 px, unrounded
    to the pixel: what a layout places a baseline by. All zero where no
    interface face is bound.
    */
    int[3] interfaceSizeMetrics(int size64) @system
    {
        mixin(recordOwn!("interfaceSizeMetrics", 0));
        import sparkles.font : hhea;

        auto base = &interfaceFaces_[0][0];
        if (!interfaceSteps_[0].present || !base.bytes.length)
            return [0, 0, 0];
        const hh = hhea(base.face);
        if (!hh.hasValue)
            return [0, 0, 0];
        const upem = long(base.face.unitsPerEm);
        return [cast(int) (hh.value.ascender * long(size64) / upem),
            cast(int) (-long(hh.value.descender) * size64 / upem),
            cast(int) (hh.value.lineGap * long(size64) / upem)];
    }

    /// `text` in the interface face at `step`, its glyph box's top-left at
    /// (`x`, `top`) device pixels; its advance, or -1 where nothing is drawn
    /// (`Painter.interfaceTextPx`). Only between `beginFrame` and `endFrame`.
    double interfaceTextPx(scope const(char)[] text, int step, bool bold, int x, int top, vec4 colour) @system
    in (inFrame_, "drawing outside a frame")
    {
        mixin(recordOwn!("interfaceTextPx", 0));
        return painter_.interfaceTextPx(text, step, bold, x, top, colour);
    }

    /// Whether the interface face at `step` — its bold face, for a bold run,
    /// where there is one — has a glyph for `cp`.
    bool interfaceMaps(int step, bool bold, dchar cp) @system
    {
        mixin(recordOwn!("interfaceMaps", 0));
        auto face = interfaceFace(step, bold);
        return face !is null && face.map.glyph(cp) != 0;
    }

    /**
    The width `text` takes in the interface face at `step`, in pixels, as
    `textRunIn` places it: what a host's measurer lays interface runs out by
    (`GLY10`). Negative where no interface face is drawn at that step.
    Measures without drawing, so it may be called outside a frame.
    */
    double interfaceWidthPx(scope const(char)[] text, int step, bool bold) @system
    {
        mixin(recordOwn!("interfaceWidthPx", 0));
        return painter_.interfaceWidthPx(text, step, bold);
    }

    /// Whether interface runs draw in the interface face (on by default):
    /// off, as for a target narrowed to no `proportionalText`, they draw in
    /// the cell font.
    void interfaceFaces(bool on) @safe pure nothrow @nogc
    {
        mixin(recordSetter!("interfaceFaces", "on"));
        painter_.interfaceFaces = on;
    }

    // The face an interface run at `step` draws in, or null.
    private CellFace* interfaceFace(int step, bool bold) @safe pure nothrow @nogc return
    {
        if (step >= firstFreeStep && step < firstFreeStep + freeSizes)
            return freeSteps_[step - firstFreeStep].present ? &freeFaces_[step - firstFreeStep] : null;
        if (step >= firstFlowStep && step < firstFlowStep + flowSizes)
            return flowSteps_[step - firstFlowStep].step.present
                ? &flowStepFaces_[][step - firstFlowStep] : null;
        if (step < 0 || step >= interfaceSteps_.length || !interfaceSteps_[step].present)
            return null;
        return bold && interfaceFaces_[step][1].bytes.length ? &interfaceFaces_[step][1]
            : &interfaceFaces_[step][0];
    }

    /**
    Binds a flow face: any face an application lays proportional text out
    in itself — another family, a weight of a variable file (`coordinates`,
    e.g. `wght` 300, 500, 800), an italic file, a colour emoji face — and
    measures and draws by handle (`flowSizeStep`, `flowWidthPx`,
    `flowTextPx`). `bytes` are borrowed and must outlive every use of the
    handle; `index` picks a collection member; `contentHash` is the caller's
    identity for these bytes where it has one, saving the canvas hashing
    them (0: the canvas hashes them whole, once per storage).

    Returns a handle ≥ 0, or -1 when the bytes hold no usable face, more
    than 16 coordinates are given, no shaping engine is linked, or
    `maxFlowFaces` (64) are bound already. Binding the same storage, member
    and coordinates again returns the same handle. Content the canvas hashed
    whole, seen again at another address (hashed whole there too), is
    rebound to it, the handle's steps dropped. A supplied identity keys only
    the storage it came with: it may be a sample of the bytes (as
    text-layout's `FlowFace.contentHash` is), and the earlier bytes may be
    gone, so nothing could confirm two storages hold the same face; other
    storage under the same identity gets a handle of its own. Each handle
    is its own atlas face (its own serial), so weights of one file never
    share glyphs. Handles are never unbound.
    */
    int flowFace(const(ubyte)[] bytes, uint index, scope const(UserCoordinate)[] coordinates,
        ulong contentHash = 0) @system
    {
        mixin(recordOwn!("flowFace", 0));
        const face = bindFlowFace(bytes, index, coordinates, contentHash);
        if (face >= 0)
            flowFaces_[][face].handedOut = true;
        return face;
    }

    private int bindFlowFace(const(ubyte)[] bytes, uint index, scope const(UserCoordinate)[] coordinates,
        ulong contentHash = 0) @system
    {
        static if (!canShape)
            return -1;
        else
        {
            if (!bytes.length || coordinates.length > maxFlowAxes)
                return -1;
            if (!flowFaces_.length)
            {
                flowFaces_.length = maxFlowFaces;
                flowStepFaces_.length = flowSizes;
            }
            auto bound = flowFaces_[][0 .. flowFaceCount_];
            bool sameMember(in FlowBinding b)
                => b.face.face.index == index && b.axes == coordinates.length
                    && b.coordinates[0 .. b.axes] == coordinates;
            // The same storage: found without hashing the bytes.
            foreach (i, ref b; bound)
                if (b.face.bytes.ptr == bytes.ptr && b.face.bytes.length == bytes.length && sameMember(b)
                        && (!contentHash || b.face.contentHash == contentHash))
                    return cast(int) i;
            // The identity: the caller's, or another binding's of the same
            // storage, or the bytes hashed whole. Only the last names the
            // content wherever it is: the handle moves to the same content
            // at another address, where the earlier bytes may be gone, so
            // no comparison can confirm a sampled or supplied match.
            ulong hash = contentHash;
            bool whole;
            if (!hash)
                foreach (ref b; bound)
                    if (b.face.bytes.ptr == bytes.ptr && b.face.bytes.length == bytes.length)
                    {
                        hash = b.face.contentHash;
                        whole = b.wholeHash;
                        break;
                    }
            if (!hash)
            {
                hash = contentHashOf(bytes, whole: true);
                whole = true;
            }
            const em = Ppem.fromInteger(16).value; // a reference em: steps size it
            // Another face of the same storage lends its parsed tables.
            CellFace* previous;
            foreach (ref b; bound)
                if (b.face.bytes.ptr == bytes.ptr && b.face.bytes.length == bytes.length
                        && b.face.face.index == index && b.face.contentHash == hash)
                {
                    previous = &b.face;
                    break;
                }
            auto face = CellFace.open(bytes, em, index, coordinates, previous, hash);
            if (!face.bytes.length)
                return -1;
            // The same content at another address: the caller's earlier
            // bytes may be gone, so the handle moves to these. Known the
            // same only when both were hashed whole.
            foreach (i, ref b; bound)
                if (whole && b.wholeHash && b.face.contentHash == hash
                        && b.face.bytes.length == bytes.length && sameMember(b))
                {
                    face.serial = b.face.serial;
                    b.face = face;
                    dropFlowSteps(cast(int) i);
                    return cast(int) i;
                }
            size_t at = flowFaceCount_;
            if (at == maxFlowFaces)
            {
                foreach (i, ref b; bound)
                    if (!b.handedOut && (at == maxFlowFaces || b.drawn < bound[at].drawn))
                        at = i;
                if (at == maxFlowFaces)
                    return -1;
                dropFlowSteps(cast(int) at);
            }
            else
                ++flowFaceCount_;
            face.serial = ++faceSerial_;
            auto b = &flowFaces_[][at];
            *b = FlowBinding.init;
            b.face = face;
            b.wholeHash = whole;
            b.axes = coordinates.length;
            b.coordinates[0 .. coordinates.length] = coordinates[];
            return cast(int) at;
        }
    }

    // Forgets the sizes flow face `face` was opened at.
    private void dropFlowSteps(int face) @system
    {
        foreach (j, ref st; flowSteps_)
            if (st.face == face)
            {
                st = FlowStep.init;
                flowStepFaces_[][j] = CellFace.init;
            }
        pruneShapers();
    }

    /**
    A step that draws flow face `face` at exactly `size64` / 64 pixels per
    em: what `flowWidthPx` measures with and `flowTextPx` draws with, through
    the same shaping, so what is measured is what is drawn. Its glyph box
    and baseline (`interfaceStep(step)`: `size` the `hhea` ascender-to-
    descender span, `ascent` the baseline below the box's top, both rounded
    to the pixel) place it. The canvas keeps `flowSizes` (64) of them and
    replaces the least recently asked for, so a step returned earlier may
    name another (face, size) later: ask each frame. -1 for an unbound
    handle, a size ≤ 0, or a face without `hhea`.
    */
    int flowSizeStep(int face, int size64) @system
    {
        mixin(recordOwn!("flowSizeStep", 0));
        static if (!canShape)
            return -1;
        else
        {
            import sparkles.base.text.layout_units : I128, Rational, U128;
            import sparkles.font : hhea;

            if (face < 0 || face >= flowFaceCount_ || size64 <= 0)
                return -1;
            ++flowClock_;
            size_t victim;
            foreach (i, ref st; flowSteps_)
            {
                if (st.step.present && st.face == face && st.size64 == size64)
                {
                    st.asked = flowClock_;
                    return cast(int) (firstFlowStep + i);
                }
                if (!flowSteps_[victim].step.present)
                    continue;
                if (!st.step.present || st.asked < flowSteps_[victim].asked)
                    victim = i;
            }
            const em = Ppem.fromRational(Rational(I128(U128(cast(ulong) size64, 0)), U128(64, 0)));
            if (!em.hasValue)
                return -1;
            auto binding = &flowFaces_[][face];
            auto base = &binding.face;
            auto opened = CellFace.open(base.bytes, em.value, base.face.index,
                binding.coordinates[0 .. binding.axes], base, base.contentHash);
            const hh = opened.bytes.length ? hhea(opened.face) : typeof(hhea(opened.face)).init;
            if (!opened.bytes.length || !hh.hasValue)
                return -1;
            opened.serial = base.serial; // its glyphs, at another em: the atlas keys them by it
            const upem = double(opened.face.unitsPerEm) * 64;
            const ascent = long(hh.value.ascender) * size64 / upem;
            const span = (long(hh.value.ascender) - hh.value.descender) * size64 / upem;
            flowStepFaces_[][victim] = opened;
            flowSteps_[victim] = FlowStep(InterfaceStep(true, cast(int) (span + 0.5),
                cast(int) (ascent + 0.5), false), face, size64, flowClock_);
            return cast(int) (firstFlowStep + victim);
        }
    }

    /**
    The `hhea` ascender, descender (positive, below the baseline) and line
    gap of flow step `step`'s face at its em, in 1/64 px, unrounded to the
    pixel — what a layout places baselines by. All zero for a step that is
    not a live flow step.
    */
    int[3] flowSizeMetrics(int step) @system
    {
        mixin(recordOwn!("flowSizeMetrics", 0));
        import sparkles.font : hhea;

        if (!isFlowStep(step))
            return [0, 0, 0];
        const i = step - firstFlowStep;
        auto face = &flowStepFaces_[][i];
        const hh = hhea(face.face);
        if (!hh.hasValue)
            return [0, 0, 0];
        const upem = long(face.face.unitsPerEm);
        const size64 = long(flowSteps_[i].size64);
        return [cast(int) (hh.value.ascender * size64 / upem),
            cast(int) (-long(hh.value.descender) * size64 / upem),
            cast(int) (hh.value.lineGap * size64 / upem)];
    }

    /**
    The width `text` takes at flow step `step`, in pixels, unrounded: the
    sum of the shaped advances `flowTextPx` places it by. Runs past the
    shaper's per-call limit (`maxClusterQuads` code points) are shaped in
    pieces, cut after a space where possible, else at a grapheme boundary;
    a cluster the face does not map is measured in the cell font and its
    fallbacks, as an interface run's is. `direction` is the shaping
    direction (`automatic`: right to left where the first strong character
    is, see `resolvedFlowDirection`; no bidi reordering inside the run —
    pass runs of one direction). Measures without drawing, so it may be
    called outside a frame; needs a bound cell font. `spacing` is letter
    spacing: pixels after each grapheme in the run's direction, laid between
    the glyphs the run shaped to, so the run keeps its shaping (Arabic stays
    joined) and its width is the shaped advance plus `spacing` per grapheme.
    Negative for a step that is not a live flow step.
    */
    double flowWidthPx(int step, scope const(char)[] text,
        ClusterDirection direction = ClusterDirection.automatic, double spacing = 0) @system
    {
        mixin(recordOwn!("flowWidthPx", 0));
        return isFlowStep(step) ? painter_.flowWidthPx(step, text, direction, spacing) : -1;
    }

    /**
    `text` at flow step `step`, its glyph box's top-left at (`x`, `top`)
    device pixels from the frame origin (plus any open offset): the baseline
    is `interfaceStep(step).ascent` pixels below `top` (`flowTextAtBaselinePx`
    takes the baseline instead). Drawn as `flowWidthPx` measures it, the pen
    starting at whole pixel `x` and each shaped piece placed at its
    unrounded pen rounded to the pixel; right to left, its glyphs occupy
    [`x`, `x` + advance) in visual order. A colour face's glyphs draw in
    their own colours, centred in the glyph box; `spacing` as `flowWidthPx`
    lays it. Returns the advance, unrounded, or -1 where nothing is drawn.
    Only between `beginFrame` and `endFrame`.
    */
    double flowTextPx(int step, scope const(char)[] text, int x, int top, vec4 colour,
        ClusterDirection direction = ClusterDirection.automatic, double spacing = 0) @system
    in (inFrame_, "drawing outside a frame")
    {
        mixin(recordOwn!("flowTextPx", 0));
        return isFlowStep(step) ? painter_.flowTextPx(step, text, x, top, colour, direction, spacing) : -1;
    }

    /// ditto, its baseline at `baseline` device pixels from the frame origin.
    double flowTextAtBaselinePx(int step, scope const(char)[] text, int x, int baseline, vec4 colour,
        ClusterDirection direction = ClusterDirection.automatic, double spacing = 0) @system
    in (inFrame_, "drawing outside a frame")
    {
        mixin(recordOwn!("flowTextAtBaselinePx", 0));
        return isFlowStep(step) ? flowTextPx(step, text, x, baseline - interfaceStep(step).ascent, colour,
            direction, spacing) : -1;
    }

    /**
    `glyphs` of flow step `step`'s face by id, each at its own place from
    (`x`, `baseline`) in device pixels from the frame origin (plus any open
    offset), rounded once to the pixel: what a layout that kept the glyphs it
    measured with draws them by. Nothing is shaped, and letter spacing and
    direction are already in the places. False, and nothing drawn, for a step
    that is not a live flow step. Only between `beginFrame` and `endFrame`.
    */
    bool flowGlyphsPx(int step, scope const(GlyphRecord)[] glyphs, float x, int baseline, vec4 colour) @system
    in (inFrame_, "drawing outside a frame")
    {
        mixin(recordOwn!("flowGlyphsPx", 0));
        return isFlowStep(step) && painter_.flowGlyphsPx(step, glyphs, x, baseline, colour);
    }

    /**
    A paragraph's run (`STX16`): its glyphs by id, in its own face at its own
    size, where layout measured them. The face is bound on first use, found
    again by its storage, and lets another have its place where no handle
    names it. One that cannot be bound counts as
    `missingFace` and shows the run's text in the cell font.
    */
    void glyphRun(in Rect rect, in GlyphLine line, in Visual v) @system
    in (inFrame_, "drawing outside a frame")
    {
        mixin(recordOwn!("glyphRun", 0));
        import sparkles.font.errors : Tag;

        // A mark, or white space: nothing of a face to draw.
        if (!line.glyphs.length && painter_.glyphRunIn(-1, rect, line, v))
            return;
        UserCoordinate[maxFlowAxes] axes;
        const n = line.face.axes.length < axes.length ? line.face.axes.length : axes.length;
        foreach (i, ref a; line.face.axes[0 .. n])
            axes[i] = UserCoordinate(Tag(a.tag), a.value);
        const face = bindFlowFace(line.face.bytes, line.face.index, axes[0 .. n]);
        const step = flowSizeStep(face, line.face.size64);
        if (face >= 0)
            flowFaces_[][face].drawn = flowClock_;
        if (painter_.glyphRunIn(step, rect, line, v))
            return;
        painter_.report.count(Degradation.missingFace);
        import sparkles.ui.geometry : Point;

        painter_.textRun(Point(rect.x + line.cells.x, rect.y + line.cells.y), line.text, v);
    }

    /// How many times this canvas has called the shaper: runs it had cached
    /// and glyphs drawn by id (`flowGlyphsPx`) count for nothing.
    ulong shapingCalls() const @safe pure nothrow @nogc => shapingCalls_;

    /// Whether flow face `face` has a glyph for `cp`: false for an unbound
    /// handle. For an application picking the face a cluster draws in.
    bool flowMaps(int face, dchar cp) @system
    {
        mixin(recordOwn!("flowMaps", 0));
        return face >= 0 && face < flowFaceCount_ && flowFaces_[][face].face.map.glyph(cp) != 0;
    }

    /// Whether `step` is a live flow step (`flowSizeStep`).
    bool isFlowStep(int step) const @safe pure nothrow @nogc
        => step >= firstFlowStep && step < firstFlowStep + flowSizes
            && flowSteps_[step - firstFlowStep].step.present;

    // The atlas serial of flow face `face`, for tests.
    package uint flowSerial(int face) @system
        => face >= 0 && face < flowFaceCount_ ? flowFaces_[][face].face.serial : 0;

    /**
    Prepares an exact specimen face independently of the interface font.
    Borrowed bytes must live until the next specimen binding. Updating only
    size or coordinates reuses the parsed face, content hash and hint scratch.
    */
    bool specimenFont(const(ubyte)[] bytes, uint index, Ppem size,
        scope const(UserCoordinate)[] coordinates, in TextMetrics metrics, ulong contentHash = 0,
        int lineHeight = 0, scope const(ubyte[][]) styles = null,
        scope const(uint)[] styleIndices = null, scope const(ulong)[] styleHashes = null,
        scope const(FallbackFace)[] extras = null) @system
    {
        mixin(recordOwn!("specimenFont", 0));
        assert(!specimenActive_);
        scope (exit) pruneShapers();
        auto bound = CellFace.open(bytes, size, index, coordinates, &specimenFaces_[0], contentHash);
        if (!bound.bytes.length)
            return false;
        const old = specimenFaces_[0];
        bound.serial = bound.sameBytes(old) && old.face.index == bound.face.index
            ? old.serial : ++faceSerial_;
        specimenFaces_[0] = bound;
        foreach (i; 1 .. specimenFaces_.length)
        {
            auto previous = specimenFaces_[i];
            auto sibling = i - 1 < styles.length
                ? CellFace.open(styles[i - 1], size,
                    i - 1 < styleIndices.length ? styleIndices[i - 1] : 0,
                    coordinates, &previous, i - 1 < styleHashes.length ? styleHashes[i - 1] : 0)
                : CellFace.init;
            if (sibling.bytes.length)
                sibling.serial = sibling.sameBytes(previous) && sibling.face.index == previous.face.index
                    ? previous.serial : ++faceSerial_;
            specimenFaces_[i] = sibling;
        }
        // Fallbacks stay at their own defaults, sized to this specimen's line,
        // rather than the UI's independently sized line.
        import sparkles.font : hhea;
        const fallbackCount = extras.length + fallbacks_.length;
        if (specimenFallbacks_.length != fallbackCount)
            specimenFallbacks_.length = fallbackCount;
        foreach (i; 0 .. fallbackCount)
        {
            const explicitFace = i < extras.length;
            if (explicitFace)
            {
                auto fb = CellFace.open(extras[i].bytes, extras[i].ppem, extras[i].faceIndex,
                    null, &specimenFallbacks_[i], extras[i].contentHash);
                if (!fb.bytes.length) return false;
                const previousFallback = specimenFallbacks_[i];
                fb.serial = fb.sameBytes(previousFallback) && previousFallback.face.index == fb.face.index
                    ? previousFallback.serial : ++faceSerial_;
                specimenFallbacks_[i] = fb;
                continue;
            }
            ref fallback = fallbacks_[i - extras.length];
            const hh = hhea(fallback.face);
            const span = hh.hasValue ? long(hh.value.ascender) - hh.value.descender : 0;
            auto em = size;
            if (lineHeight > 0 && span > 0)
            {
                const scaled = scaledPpem(Ppem.fromInteger(lineHeight).value,
                    fallback.face.unitsPerEm, cast(ulong) span);
                if (scaled.hasValue)
                    em = scaled.value;
            }
            auto fb = CellFace.open(fallback.bytes, em, fallback.face.index, null,
                &specimenFallbacks_[i], fallback.contentHash);
            fb.serial = fallback.serial;
            specimenFallbacks_[i] = fb;
        }
        specimenMetrics_ = metrics;
        specimenMetrics_.present = true;
        return true;
    }

    /// Selects the specimen for draws in this scope, preserving previous draws.
    bool beginSpecimen(int cellW, int cellH) @system
    {
        mixin(recordOwn!("beginSpecimen", 0));
        if (specimenActive_ || !specimenMetrics_.present)
            return false;
        import std.algorithm.mutation : swap;
        swap(faces_, specimenFaces_);
        swap(fallbacks_, specimenFallbacks_);
        swap(textMetrics_, specimenMetrics_);
        swap(textRendering_, specimenRendering_);
        painter_.textRendering = textRendering_;
        savedGrid_ = painter_.metrics;
        auto grid = savedGrid_;
        grid.cellW = cellW > 0 ? cellW : 1;
        grid.cellH = cellH > 0 ? cellH : 1;
        painter_.fontMetrics(grid);
        specimenActive_ = true;
        return true;
    }

    /// Restores the interface font and grid; harmless after a failed begin.
    void endSpecimen() @system
    {
        mixin(recordOwn!("endSpecimen", 0));
        if (!specimenActive_)
            return;
        import std.algorithm.mutation : swap;
        swap(faces_, specimenFaces_);
        swap(fallbacks_, specimenFallbacks_);
        swap(textMetrics_, specimenMetrics_);
        swap(textRendering_, specimenRendering_);
        painter_.textRendering = textRendering_;
        painter_.fontMetrics(savedGrid_);
        specimenActive_ = false;
    }

    /// Glyphs drawn from fallback faces in specimen scopes this frame.
    uint specimenFallbackGlyphs() const @safe pure nothrow @nogc => specimenFallbackGlyphs_;
    /// Natural runs that needed the grid fallback in specimen scopes this frame.
    uint specimenGridFallbacks() const @safe pure nothrow @nogc => specimenGridFallbacks_;

    /// Settings used only inside specimen scopes. Atlas keys already separate
    /// hinted pixels; changing this does not invalidate interface glyphs.
    void specimenTextRendering(in TextRendering settings) @safe pure nothrow @nogc
    {
        mixin(recordSetter!("specimenTextRendering", "settings"));
        if (specimenActive_)
        {
            textRendering_ = settings;
            painter_.textRendering = settings;
        }
        else
            specimenRendering_ = settings;
    }

    // The faces a cluster is looked up in, in order: the cell font's face of
    // the run's style, then the fallbacks — a colour face first when the
    // cluster presents as an emoji.
    private CellFace* orderedFace(in GlyphRequest r, size_t position) @system
    {
        auto styled = &faces_[faces_[r.style].bytes.length ? r.style : FaceStyle.regular];
        if (!r.emoji)
        {
            if (position == 0) return styled;
            --position;
        }
        foreach (colour; [r.emoji, !r.emoji])
        {
            foreach (ref f; fallbacks_)
                if (f.colour == colour)
                {
                    if (position == 0) return &f;
                    --position;
                }
            if (colour && r.emoji)
            {
                if (position == 0) return styled;
                --position;
            }
        }
        assert(false, "face position must be within the bound fallback list");
    }

    // Glyph `gid` of `face` from the atlas: in colour where the face has a
    // colour form for it — refitted at the exact smaller size when it is
    // larger than the cells `r` names — else its outline, hinted as the text
    // rendering asks.
    private GlyphOutcome glyphFrom(CellFace* face, uint gid, in GlyphRequest r, out GlyphQuad quad) @system
    {
        AtlasGlyph g;
        auto outcome = AtlasOutcome.noColour;
        vec4 geometry;
        bool directGlyph;
        if (directGlyphs_.length)
        if (auto direct = coverageKey(face.inst, face.serial, gid, face.ppem,
                textRendering_.hinting == Hinting.light) in directGlyphs_)
        {
            g = directGlyphRecords_[][*direct].glyph;
            geometry = directGlyphRecords_[][*direct].metadata;
            directGlyph = true;
            outcome = AtlasOutcome.placed;
        }
        if (face.colour)
        {
            const fg = foregroundOf(r.colour);
            outcome = atlas_.getColour(face.inst, face.serial, gid, face.ppem, fg, g);
            ulong a = 1, b = 1;
            const right = g.bearingX + g.width;
            if (r.fitWidth > 0 && right > r.fitWidth)
            {
                a = r.fitWidth;
                b = right;
            }
            if (r.fitHeight > 0 && ulong(g.height) * a > ulong(r.fitHeight) * b)
            {
                a = r.fitHeight;
                b = g.height;
            }
            if (outcome == AtlasOutcome.placed && a != b)
            {
                const smaller = scaledPpem(face.ppem, a, b);
                AtlasGlyph fitted;
                if (smaller.hasValue && atlas_.getColour(face.inst, face.serial, gid, smaller.value, fg,
                        fitted) == AtlasOutcome.placed)
                    g = fitted;
            }
        }
        if (outcome == AtlasOutcome.noColour)
            outcome = atlas_.get(face.inst, face.serial, gid, face.ppem, g,
                textRendering_.hinting == Hinting.light ? &face.hints : null);
        final switch (outcome)
        {
            case AtlasOutcome.placed:
                if (specimenActive_)
                    foreach (ref fallback; fallbacks_)
                        if (face is &fallback)
                            ++specimenFallbackGlyphs_;
                enum float side = GlyphAtlas.pageSize;
                quad = GlyphQuad(g.page + 1, g.colour, v4(g.x / side, g.y / side,
                    (g.x + g.width) / side, (g.y + g.height) / side),
                    g.width, g.height, g.bearingX, g.bearingY);
                if (directGlyph) quad.texRect = geometry;
                return GlyphOutcome.drawn;
            case AtlasOutcome.blank:
            case AtlasOutcome.noColour:
                return GlyphOutcome.blank;
            case AtlasOutcome.refused:
                return GlyphOutcome.refused;
            case AtlasOutcome.full:
                return GlyphOutcome.full;
        }
    }

    // A codepoint's glyph (`isGlyphSource`), from the first face in
    // `faceOrder` that maps it.
    private GlyphOutcome resolveGlyph(in GlyphRequest r, out GlyphQuad quad) @system
    {
        if (!textMetrics_.present)
            return GlyphOutcome.noGlyph;
        foreach (position; 0 .. fallbacks_.length + 1)
        {
            auto face = orderedFace(r, position);
            const gid = face.map.glyph(r.cp);
            if (gid != 0)
                return glyphFrom(face, gid, r, quad);
        }
        if (r.cp == ' ') return GlyphOutcome.blank;
        // A preview must show the selected face's missing-glyph form rather
        // than silently hiding characters no selected or fallback face maps.
        if (specimenActive_)
            return glyphFrom(&faces_[FaceStyle.regular], 0, r, quad);
        return GlyphOutcome.noGlyph;
    }

    /// Collect coverage misses while measuring natural runs, then join them
    /// before drawing. Font bindings must remain valid until finish returns.
    void beginGlyphPreparation(uint workers = 2, CoverageMode coverageMode = CoverageMode.cpu,
        bool profile = false) @safe nothrow
    {
        mixin(recordSetter!("beginGlyphPreparation", "workers", "coverageMode", "profile"));
        static if (canShape)
        {
            atlas_.beginPreparation();
            preparingGlyphs_ = true;
            rasterWorkers_ = workers;
            coverageMode_ = coverageMode;
            profileCoverage_ = profile;
        }
    }

    /// Completes CPU tiles; atlas placement and subsequent uploads stay here.
    CoverageWork finishGlyphPreparation() @system
    {
        mixin(recordOwn!("finishGlyphPreparation", 0));
        CoverageWork work;
        static if (canShape)
        {
            import core.time : MonoTime;
            const start = profileCoverage_ ? MonoTime.currTime : MonoTime.init;
            const previousGlyphs = directGlyphRecords_.length;
            preparingGlyphs_ = false;
            if (coverageMode_ != CoverageMode.cpu && prepareCoveragePipeline())
                work = atlas_.finishGeometry(rasterWorkers_, coverageMode_, profileCoverage_, (in GlyphKey key, in RasterTile tile) {
                    if (!tile.geometry.length) return;
                    const first = geometryEdges_.length;
                    const end = first + tile.geometry.length;
                    const padded = (end + 511) & ~size_t(511);
                    const previousBytes = ((first + 511) & ~size_t(511)) * vec4.sizeof;
                    const addedBytes = padded * vec4.sizeof - previousBytes;
                    if (end > 512 * 256 || uploaded_ + addedBytes > config_.uploadBudget) return;
                    uploaded_ += addedBytes;
                    geometryEdges_ ~= tile.geometry[];
                    const m = tile.metrics;
                    const id = cast(uint)directGlyphRecords_.length;
                    directGlyphRecords_ ~= DirectGlyph(AtlasGlyph(directCoverageFlag,
                        false, 0, 0, m.width, m.height, m.bearingX, m.bearingY),
                        v4(cast(float)first, cast(float)tile.layout.stride,
                            tile.unionCoverage ? 1 : 0, cast(float)tile.layout.bandHeight));
                    directGlyphs_[key] = id;
                });
            else work = atlas_.finishPreparation(rasterWorkers_, profileCoverage_);
            work.publishedGlyphs = directGlyphRecords_.length - previousGlyphs;
            if (profileCoverage_) work.batchNs = (MonoTime.currTime - start).total!"nsecs";
        }
        return work;
    }

    // A glyph by its id in the face of the step the request names.
    private GlyphOutcome resolveGlyphId(uint glyph, in GlyphRequest r, out GlyphQuad quad) @system
    {
        auto face = interfaceFace(r.interfaceStep, false);
        if (face is null)
            return GlyphOutcome.noGlyph;
        auto outcome = glyphFrom(face, glyph, r, quad);
        if (outcome == GlyphOutcome.full && atlas_.reclaimColdPages())
            outcome = glyphFrom(face, glyph, r, quad);
        return outcome;
    }

    // Shape using the first face covering the entire run, then resolve its
    // glyphs. Unsupported runs remain available to the painter's grid fallback.
    private GlyphOutcome resolveCluster(in ClusterRequest r, scope GlyphQuad[] quads, out size_t count) @system
    {
        static if (!canShape)
            return GlyphOutcome.noGlyph;
        else
        {
            import sparkles.base.text.utf : convertPrefix, UtfMode;
            import sparkles.font.cluster_shaping : ClusterGlyph, maxClusterGlyphs, shapeCluster;

            static assert(maxClusterGlyphs == maxClusterQuads,
                "the painter's quads and the font seam's glyphs are one cap");

            // Interface runs are always shaped: their advances are their
            // placement (`UVK20`), not a refinement of a cell grid's.
            if (!textMetrics_.present || !r.cps.length
                    || (!textRendering_.shaping && r.first.interfaceStep < 0))
                return GlyphOutcome.noGlyph;
            auto face = clusterFace(r);
            if (face is null)
                return GlyphOutcome.noGlyph;
            const glyphs = clusterGlyphs(face, r);
            // Not shaped. Shaped to no glyphs (nothing but scalars the shaper
            // deleted) is drawn: nothing, its spacing the advance.
            if (glyphs is null)
                return GlyphOutcome.noGlyph;
            // Letter spacing, between the glyphs the run shaped to.
            double[maxClusterQuads + 1] gaps = 0;
            if (r.spacing != 0)
            {
                char[maxClusterQuads * 4] text;
                const encoded = convertPrefix(cast(const(dchar)[]) r.cps, text[], UtfMode.replacement);
                letterSpacingGaps(glyphs, text[0 .. encoded.written], r.spacing,
                    shapedRightToLeft(r.cps, r.direction), gaps[0 .. glyphs.length + 1]);
            }
            const before = atlas_.framePins();
            foreach (attempt; 0 .. 2)
            {
                count = 0;
                bool pressure;
                double pen = 0;
                static int nearest(double v) => cast(int)(v >= 0 ? v + 0.5 : v - 0.5);
                foreach (gi, g; glyphs)
                {
                    pen += gaps[gi];
                    if (g.glyph == 0)
                    {
                        atlas_.restorePins(before);
                        return GlyphOutcome.noGlyph;
                    }
                    if (r.measureOnly)
                    {
                        if (preparingGlyphs_ && !face.colour && (!directGlyphs_.length
                            || (coverageKey(face.inst, face.serial, g.glyph,
                                face.ppem, textRendering_.hinting == Hinting.light) in directGlyphs_) is null))
                            atlas_.prepare(face.inst, face.serial, g.glyph, face.ppem,
                                textRendering_.hinting == Hinting.light ? &face.hints : null);
                        pen += g.advance;
                        continue;
                    }
                    GlyphQuad q;
                    const outcome = glyphFrom(face, g.glyph, r.first, q);
                    if (outcome == GlyphOutcome.drawn)
                    {
                        q.dx = nearest(pen + g.xOffset);
                        q.dy = nearest(g.yOffset);
                        if (count < quads.length)
                            quads[count++] = q;
                    }
                    else if (outcome == GlyphOutcome.full) { pressure = true; break; }
                    else if (outcome != GlyphOutcome.blank)
                    {
                        atlas_.restorePins(before);
                        return outcome;
                    }
                    pen += g.advance;
                }
                pen += gaps[glyphs.length];

                if (pressure)
                {
                    atlas_.restorePins(before);
                    if (attempt == 0 && atlas_.reclaimColdPages()) continue;
                    return GlyphOutcome.full;
                }
                if (r.advance !is null)
                {
                    // The request borrows a mutable output slot for this call;
                    // `in` freezes the request, not the caller-owned result.
                    () @trusted { *cast(double*) r.advance = pen; }();
                }
                return GlyphOutcome.drawn;
            }
            assert(false, "a run returns or retries exactly once");
        }
    }

    static if (canShape)
    {
        private CellFace* clusterFace(in ClusterRequest r) @system
        {
            static bool covers(CellFace* face, in ClusterRequest r)
            {
                bool all = true;
                foreach (cp; r.cps) all &= !shownCodepoint(cp) || face.map.glyph(cast(dchar) cp) != 0;
                return all;
            }
            // An interface run is the interface face's whole, or not shaped.
            if (r.first.interfaceStep >= 0)
            {
                auto face = interfaceFace(r.first.interfaceStep, r.first.style == FaceStyle.bold);
                return face !is null && covers(face, r) ? face : null;
            }
            foreach (position; 0 .. fallbacks_.length + 1)
            {
                auto face = orderedFace(r.first, position);
                if (covers(face, r)) return face;
            }
            return null;
        }

        private const(imported!"sparkles.font.cluster_shaping".ClusterGlyph)[]
            clusterGlyphs(CellFace* face, in ClusterRequest r) @system
        {
            import sparkles.base.text.utf : convertPrefix, UtfMode;
            import sparkles.font.cluster_shaping : ClusterGlyph, shapeCluster;
            size_t shape(scope ClusterGlyph[] output)
            {
                import sparkles.font.cluster_shaping : ClusterShapeStatus;
                import sparkles.ui_vulkan.prepared_runs : shapeFailed;

                auto shaper = shaperFor(face);
                if (shaper is null) return shapeFailed;
                ++shapingCalls_;
                char[maxClusterQuads * 4] text;
                const encoded = convertPrefix(cast(const(dchar)[]) r.cps, text[], UtfMode.replacement);
                ClusterShapeStatus status;
                const n = shapeCluster(shaper, text[0 .. encoded.written],
                    face.ppem.numerator, face.ppem.denominator, output, r.direction, &status);
                return status == ClusterShapeStatus.shaped ? n : shapeFailed;
            }
            // The caches differ in size, so not in type.
            if (r.first.interfaceStep >= firstFlowStep)
                return flowRuns_.prepare(face.serial, face.ppem, face.inst.coords, r.cps, &shape, r.direction);
            return r.first.interfaceStep >= 0
                ? interfaceRuns_.prepare(face.serial, face.ppem, face.inst.coords, r.cps, &shape, r.direction)
                : preparedRuns_.prepare(face.serial, face.ppem, face.inst.coords, r.cps, &shape, r.direction);
        }

        // Keep only exact file storage still borrowed by a bound context.
        // Content identity alone cannot keep an old allocation alive.
        private void pruneShapers() @system
        {
            foreach (ref slot; shapers_)
            {
                if (!slot.tried) continue;
                bool bound;
                void check(in CellFace face) {
                    const old = slot.instance.face;
                    bound |= face.bytes.length && face.bytes.ptr == old.bytes.ptr
                        && face.bytes.length == old.bytes.length && face.face.index == old.index;
                }
                foreach (ref face; faces_) check(face);
                foreach (ref face; specimenFaces_) check(face);
                foreach (ref face; fallbacks_) check(face);
                foreach (ref face; specimenFallbacks_) check(face);
                foreach (ref step; interfaceFaces_)
                    foreach (ref face; step) check(face);
                foreach (ref face; freeFaces_) check(face);
                foreach (ref binding; flowFaces_[]) check(binding.face);
                foreach (ref face; flowStepFaces_[]) check(face);
                if (!bound) slot.release();
            }
        }

        // A retained face's coordinates/size change without reallocating its
        // HarfBuzz objects and multi-megabyte phantom-point workspace.
        private imported!"sparkles.font.cluster_shaping".ClusterShaper* shaperFor(CellFace* face) @system
        {
            foreach (ref slot; shapers_)
                if (slot.tried && slot.serial == face.serial)
                {
                    slot.update(face.inst);
                    return slot.handle;
                }
            // The first free slot, else the oldest face's (the table is small,
            // and a face no longer bound is not shaped with again).
            size_t pick;
            foreach (i, ref slot; shapers_)
                if (!slot.tried || slot.serial < shapers_[pick].serial)
                {
                    pick = i;
                    if (!slot.tried)
                        break;
                }
            shapers_[pick].release();
            shapers_[pick].make(face.serial, face.inst);
            return shapers_[pick].handle;
        }
    }
    else private void pruneShapers() @safe pure nothrow @nogc {}

    // The atlas's pages made on the device — one byte a texel for coverage,
    // premultiplied RGBA for colour — and the regions drawn since the last
    // frame staged into them.
    private VkResult stageAtlas() @system
    {
        enum side = GlyphAtlas.pageSize;
        static immutable VkFormat[2] formats = [VkFormat.VK_FORMAT_R8_UNORM, VkFormat.VK_FORMAT_R8G8B8A8_UNORM];
        foreach (colour; [false, true])
            while (atlasImages_[colour].length < atlas_.pageCount(colour))
            {
                atlasImages_[colour].put(GpuImage.init);
                atlasGenerations_[colour].put(0);
            }
        VkResult result = VkResult.VK_SUCCESS;
        ubyte[] rows;
        atlas_.takeDirty((in DirtyRegion d) {
            if (result < 0)
                return false;
            ref image = atlasImages_[d.colour][][d.page];
            ref generation = atlasGenerations_[d.colour][][d.page];
            const required = atlas_.pageGeneration(d.page, d.colour);
            if (image.handle is null || generation != required)
            {
                GpuImage replacement;
                const made = GpuImage.create(replacement, *device_, *memory_, formats[d.colour],
                    VkExtent2D(side, side), VkImageUsageFlagBits.VK_IMAGE_USAGE_SAMPLED_BIT
                    | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
                if (made.hasError) { result = made.error; return false; }
                if (image.handle !is null) retire(image);
                image = replacement;
                generation = required;
            }
            const texel = d.colour ? 4 : 1;
            const pixels = atlas_.page(d.page, d.colour);
            const(ubyte)[] data = pixels;
            if (!d.whole)
            {
                const span = size_t(d.width) * texel;
                rows.length = span * d.height;
                foreach (y; 0 .. d.height)
                {
                    const from = (size_t(d.y + y) * side + d.x) * texel;
                    rows[y * span .. (y + 1) * span] = pixels[from .. from + span];
                }
                data = rows;
            }
            if (tap_ !is null)
                tap_.upload(d.colour ? TapTexture.colourPage : TapTexture.coveragePage, d.page, side, side,
                    d.x, d.y, d.width, d.height, texel, Texels.asGiven, data);
            auto staged = uploads_.stage(slot_, atlasImages_[d.colour][][d.page].handle,
                d.whole ? VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED
                    : VkImageLayout.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                data, texel, VkOffset2D(d.x, d.y), VkExtent2D(d.width, d.height));
            if (staged.hasError)
                result = staged.error;
            return !staged.hasError;
        });
        return result;
    }

    /// How text is rendered from here on. A change that alters glyph pixels
    /// (hinting) starts the glyph atlas over — at the next frame when one is
    /// open, whose recorded quads still point into it. Hinted and unhinted
    /// glyphs are cached apart, so a frame may hold both.
    void textRendering(in TextRendering settings) @system
    {
        mixin(recordOwn!("textRendering", 0));
        if (settings.hinting != textRendering_.hinting)
        {
            if (inFrame_)
                atlasStale_ = true;
            else
                atlas_.reset();
        }
        textRendering_ = settings;
    }

    /// ditto
    TextRendering textRendering() const @safe pure nothrow @nogc => textRendering_;

    /// The loupe drawn over every frame from the next on, or none. It needs a
    /// target that allows transfers both ways; on another it is not drawn.
    void loupe(in Loupe l) @safe pure nothrow @nogc
    {
        mixin(recordSetter!("loupe", "l"));
        loupe_ = l;
    }

    // The loupe, after the pass: the target to the general layout, its
    // `source` blitted `scale` times larger with nearest filtering — each
    // pixel a block, exactly as composited — unless the two overlap.
    private void recordLoupe(ref VkImageLayout layout, ref VkPipelineStageFlags stage,
        ref VkAccessFlags access) @system
    {
        with (VkImageUsageFlagBits)
            if (!loupe_.shown || loupe_.scale < 1
                || !(target_.usage & VK_IMAGE_USAGE_TRANSFER_SRC_BIT)
                || !(target_.usage & VK_IMAGE_USAGE_TRANSFER_DST_BIT))
                return;
        // Laid out in display pixels; the blit's rectangles turned onto the
        // target (`UVK39`).
        const display = displayExtent(target_);
        const w = int(display.width), h = int(display.height);
        static int clampTo(int v, int hi) => v < 0 ? 0 : v > hi ? hi : v;
        // From the frame's origin, as every pixel coordinate is.
        const sx = loupe_.sourceX + originX_, sy = loupe_.sourceY + originY_;
        const lx = loupe_.x + originX_, ly = loupe_.y + originY_;
        const sx0 = clampTo(sx, w), sy0 = clampTo(sy, h);
        const sx1 = clampTo(sx + loupe_.sourceWidth, w);
        const sy1 = clampTo(sy + loupe_.sourceHeight, h);
        const dx0 = clampTo(lx, w), dy0 = clampTo(ly, h);
        // Whole source pixels only, so every block is `scale` square.
        const cols = (clampTo(lx + (sx1 - sx0) * loupe_.scale, w) - dx0) / loupe_.scale;
        const rows = (clampTo(ly + (sy1 - sy0) * loupe_.scale, h) - dy0) / loupe_.scale;
        const dx1 = dx0 + cols * loupe_.scale, dy1 = dy0 + rows * loupe_.scale;
        const overlaps = sx0 < dx1 && dx0 < sx0 + cols && sy0 < dy1 && dy0 < sy0 + rows;
        if (cols <= 0 || rows <= 0 || overlaps)
            return;
        with (VkPipelineStageFlagBits) with (VkAccessFlagBits)
        {
            transition(*device_, commands_, target_.image, layout, VkImageLayout.VK_IMAGE_LAYOUT_GENERAL,
                stage, access, VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT);
            const colour = VkImageSubresourceLayers(
                aspectMask: VkImageAspectFlagBits.VK_IMAGE_ASPECT_COLOR_BIT, layerCount: 1);
            const src = turnedBox(ScissorBox(sx0, sy0, cols, rows), w, h, target_.turn);
            const dst = turnedBox(ScissorBox(dx0, dy0, dx1 - dx0, dy1 - dy0), w, h, target_.turn);
            VkImageBlit region = {
                srcSubresource: colour,
                srcOffsets: [VkOffset3D(src.x, src.y, 0), VkOffset3D(src.x + src.w, src.y + src.h, 1)],
                dstSubresource: colour,
                dstOffsets: [VkOffset3D(dst.x, dst.y, 0), VkOffset3D(dst.x + dst.w, dst.y + dst.h, 1)],
            };
            device_.cmdBlitImage(commands_, target_.image, VkImageLayout.VK_IMAGE_LAYOUT_GENERAL,
                target_.image, VkImageLayout.VK_IMAGE_LAYOUT_GENERAL, 1, &region,
                VkFilter.VK_FILTER_NEAREST);
            layout = VkImageLayout.VK_IMAGE_LAYOUT_GENERAL;
            stage = VK_PIPELINE_STAGE_TRANSFER_BIT;
            access = VK_ACCESS_TRANSFER_WRITE_BIT;
        }
    }

    /// A label's size in device pixels, as `labelPx` lays it out in the
    /// cell of the last frame begun.
    int[2] labelSizePx(scope const(char)[] text) const @system => painter_.labelSizePx(text);

    /// How many glyph atlas pages are on the device: coverage pages, or colour ones.
    size_t atlasPages(bool colour = false) const @safe pure nothrow @nogc
    {
        size_t count;
        foreach (ref image; atlasImages_[colour][])
            if (image.handle !is null) ++count;
        return count;
    }

    /// Coverage blocks prepared for this frame's experimental GPU path.
    size_t gpuCoverageGlyphs() const @safe pure nothrow @nogc => directGlyphRecords_.length;

    /**
    Forgets the framebuffers made for the target views handed in so far,
    each destroyed once the frames in flight that drew through it have
    completed. For the host to call when it destroys the views — a swapchain
    rebuilt at the same size — since a framebuffer outliving its view is
    invalid, and a new view may reuse the old one's handle.
    */
    void releaseTargets() @system
    {
        mixin(recordOwn!("releaseTargets", 0));
        foreach (ref f; framebuffers_[])
            retired_.put(Retired(framebuffer: f.framebuffer, needed: lastSerial));
        framebuffers_.clear();
    }

    /**
    Destroys everything the canvas made. The host first waits for the device
    to finish every frame the canvas recorded. Idempotent, and possible after
    a lost device (`UVK33`).
    */
    void destroy() @system
    {
        CanvasRecorder.close(recorder_);
        recorder_ = null;
        atlas_.stopPreparation();
        if (device_ is null)
            return;
        coveragePipelines_.destroy(*device_);
        coveragePipelinesReady_ = false;
        effects_.destroy();
        effectsReady_ = false;
        foreach (ref image; geometryImages_[]) image.destroy(*device_, *memory_);
        geometryImages_.clear();
        foreach (ref r; retired_[])
            destroyRetired(r);
        retired_.clear();
        foreach (ref f; framebuffers_[])
            device_.destroyFramebuffer(device_.device, f.framebuffer, null);
        framebuffers_.clear();
        foreach (ref e; images_[])
            if (e.handle.valid)
                e.image.destroy(*device_, *memory_);
        images_.clear();
        foreach (ref sheet; atlasImages_)
        {
            foreach (ref page; sheet[])
                page.destroy(*device_, *memory_);
            sheet.clear();
        }
        foreach (ref generations; atlasGenerations_) generations.clear();
        placeholder_.destroy(*device_, *memory_);
        foreach (ref p; pools_[])
            device_.destroyDescriptorPool(device_.device, p.pool, null);
        pools_.clear();
        slotSets_.clear();
        slotBound_.clear();
        slotEpoch_.clear();
        uploads_.discard();
        buffers_.destroy();
        static if (canShape)
            foreach (ref slot; shapers_)
                slot.release();
        arena_.destroy();
        pipelines_.destroy(*device_);
        device_ = null;
    }

    /**
    Binds the image registry handles resolve against (`IMG3`), which must
    outlive the canvas. Cached entries are keyed by (registry, handle,
    generation), so switching registry evicts nothing; an entry goes when
    its registry no longer holds it at that generation (checked as each
    frame begins), or with `releaseCaches`.
    */
    void images(const(ImageRegistry)* registry) @system
    {
        if (registry is registry_)
            return;
        registry_ = registry;
    }

    /// The registry bound now, so a component that binds its own for part
    /// of a frame can put back the one it found (`UVX11`).
    const(ImageRegistry)* boundImages() const @safe pure nothrow @nogc => registry_;

    /**
    Binds the effect registry a bracket's id resolves against (`EFX13`), which
    must outlive the canvas. A bracket, nested or not, whose record carries
    passes for this device's Vulkan version is run (`UVK15`); one
    without, or with no registry bound, paints its contents unaffected.
    */
    void effects(const(EffectRegistry)* registry) @safe pure nothrow @nogc
    {
        effectRegistry_ = registry;
    }

    /// Sets the clock the passes read as `uTime`, in seconds: the host calls
    /// it once a frame, or pins it for a reproducible capture (`DBG1`).
    void effectClock(float seconds) @safe pure nothrow @nogc
    {
        effectTime_ = seconds;
    }

    /**
    Hands `tap` what each frame lowers to from the next `endFrame` on — its
    quad records and draw runs — and every texel uploaded to the textures
    they read, or stops with null (RHI P2). For a tool that draws the same
    frames another way; it changes nothing the canvas draws.
    */
    void frameTap(FrameTap tap) @safe pure nothrow @nogc
    {
        tap_ = tap;
    }

    // The state the recorder writes whenever it changes.
    private Ambient ambient() const @safe pure nothrow @nogc
        => Ambient(effectTime: effectTime_, effectsBound: effectRegistry_ !is null,
            images: registry_);

    /// How many effect-pass pipelines the canvas has made.
    size_t effectPrograms() const @safe pure nothrow @nogc => effects_.programCount;

    /// How many images the effect brackets hold (`EFX11`).
    size_t effectImages() const @safe pure nothrow @nogc => effects_.imageCount;

    /// Whether the device was lost (`UVK33`).
    bool lost() const => lost_;

    /// How many images are cached on the device.
    size_t cachedImages() const
    {
        size_t n;
        foreach (ref e; images_[])
            n += e.handle.valid;
        return n;
    }

    /// How many target formats have a pipeline.
    size_t pipelineCount() const => pipelines_.formatCount + coveragePipelines_.formatCount;

    /// What making its pipelines cost, as the driver reported it (`PRF16`).
    PipelineCompiles pipelineCompiles() const
    {
        const a = pipelines_.compiles, b = coveragePipelines_.compiles;
        return PipelineCompiles(a.compiled + b.compiled, a.fromCache + b.fromCache,
            a.unreported + b.unreported, a.nanos + b.nanos);
    }

    /// How many image uploads the canvas has staged since it was created
    /// (`UVK23`).
    ulong imageUploads() const => imageUploads_;

    /// How many descriptor sets the canvas has written, and how many times a
    /// slot's pools started over, since it was created. A frame that binds
    /// what the slot's last frame bound writes none.
    ulong descriptorWrites() const => descriptorWrites_;
    /// ditto
    ulong descriptorResets() const => descriptorResets_;

    // -------------------------------------------------------------------
    // The canvas concept, through the batcher
    // -------------------------------------------------------------------

    static foreach (name; ["fillRect", "textRun", "textRunIn", "glyph", "line", "rule",
            "scrollbar", "fillSpan", "image", "pushClip", "popClip", "pushShift", "popShift", "pushEffect",
            "popEffect", "fillPx", "outlinePx", "roundedPx", "shadowPx", "eraseOutsidePx", "clipPx",
            "unclipPx", "resetClips", "pushOffsetPx",
            "popOffsetPx", "imageQuadPx", "imageSourcePx", "imageMappedPx", "clusterPx", "labelPx"])
        mixin("/// Through `Painter." ~ name ~ "`; only between `beginFrame` and `endFrame`.\n"
            ~ "void " ~ name ~ "(Args...)(auto ref Args args) @system\n"
            ~ "in (inFrame_, \"drawing outside a frame\")\n"
            ~ "{ if (recorder_ !is null) recorder_.enter(ambient());"
            ~ "scope (exit) if (recorder_ !is null) { auto all = fullParameters!(Painter!CanvasImages." ~ name ~ ")(args);"
            ~ "recorder_.leave!(forwardedOp!\"" ~ name ~ "\")(all.expand); }"
            ~ "painter_." ~ name ~ "(args); }");

    /// Shaped specimen text in pixels, returning its actual advance.
    int naturalTextPx(Args...)(auto ref Args args) @system
    {
        if (recorder_ !is null) recorder_.enter(ambient());
        scope (exit) if (recorder_ !is null)
        {
            auto all = fullParameters!(Painter!CanvasImages.naturalTextPx)(args);
            recorder_.leave!(forwardedOp!"naturalTextPx")(all.expand);
        }
        const before = painter_.report[Degradation.unshapedCluster];
        const advance = painter_.naturalTextPx(args);
        if (specimenActive_)
            specimenGridFallbacks_ += painter_.report[Degradation.unshapedCluster] - before;
        return advance;
    }

    /// Its advance without rasterization or drawing.
    int naturalTextWidthPx(Args...)(auto ref Args args) @system
    {
        if (recorder_ !is null) recorder_.enter(ambient());
        scope (exit) if (recorder_ !is null)
        {
            auto all = fullParameters!(Painter!CanvasImages.naturalTextWidthPx)(args);
            recorder_.leave!(forwardedOp!"naturalTextWidthPx")(all.expand);
        }
        return painter_.naturalTextWidthPx(args);
    }

    /**
    Inspect the glyph at a run-local pixel x using the same selected face and
    cached shaping as drawing. Call while the desired font context is active.
    The result owns its names; it borrows no font or atlas memory.
    */
    GlyphInspection inspectTextPx(scope const(char)[] text, double x,
        bool bold = false, bool italic = false,
        ClusterDirection direction = ClusterDirection.automatic, bool grid = false) @system
    {
        import sparkles.base.text.grapheme : byGraphemeCluster, emojiPresentation, visibleWidth;
        import sparkles.base.text.utf : convertPrefix, UtfMode;

        // It may load fallback faces and shape, as drawing does.
        mixin(recordOwn!("inspectTextPx", 0));
        GlyphInspection result;
        if (!textMetrics_.present || x < 0) return result;
        dchar[maxClusterQuads] cps;
        const decoded = convertPrefix(text, cps[], UtfMode.replacement);
        if (!decoded.written || decoded.consumed != text.length) return result;
        auto request = GlyphRequest(cps[0], faceStyle(bold, italic),
            emojiPresentation(cast(const(uint)[]) cps[0 .. decoded.written]));
        static if (canShape)
        {
            auto r = ClusterRequest(cast(const(uint)[]) cps[0 .. decoded.written], request,
                null, true, direction);
            auto shapedFace = textRendering_.shaping && !grid ? clusterFace(r) : null;
            if (shapedFace !is null)
            {
                const glyphs = clusterGlyphs(shapedFace, r);
                bool valid = glyphs.length != 0;
                foreach (g; glyphs) valid &= g.glyph != 0;
                double pen = 0;
                foreach (g; valid ? glyphs : null)
                {
                    if (!g.glyph) break;
                    if (g.advance > 0 && x >= pen && x < pen + g.advance)
                    {
                        result = inspectFace(shapedFace, g.glyph);
                        result.shaped = true;
                        result.cluster = g.cluster;
                        result.start = g.cluster;
                        result.end = text.length;
                        foreach (other; glyphs)
                            if (other.cluster > g.cluster && other.cluster < result.end)
                                result.end = other.cluster;
                        expandInspectionSource(result, text);
                        foreach (other; glyphs)
                            if (other.cluster >= result.start && other.cluster < result.end)
                                result.glyphs ~= other.glyph;
                        result.advance = g.advance;
                        result.xOffset = g.xOffset;
                        result.yOffset = g.yOffset;
                        result.flags = g.flags;
                        return result;
                    }
                    pen += g.advance;
                }
                if (valid) return result;
            }
        }
        // Drawing fell back to cell clusters: use that exact face order too.
        request.style = FaceStyle.regular;
        double pen = 0;
        size_t offset;
        foreach (cluster; text.byGraphemeCluster)
        {
            const cells = cast(int) visibleWidth(cluster.slice);
            const width = (cells > 0 ? cells : 1) * painter_.metrics.cellW;
            if (x >= pen && x < pen + width)
            {
                dchar[maxClusterQuads] part;
                const n = convertPrefix(cluster.slice, part[], UtfMode.replacement);
                request.cp = part[0];
                request.emoji = emojiPresentation(cast(const(uint)[]) part[0 .. n.written]);
                bool needsShaping;
                foreach (cp; part[1 .. n.written]) needsShaping |= cp != 0xFE0E && cp != 0xFE0F;
                static if (canShape)
                    if (textRendering_.shaping && needsShaping)
                    {
                        auto clusterRequest = ClusterRequest(cast(const(uint)[]) part[0 .. n.written],
                            request, null, true, ClusterDirection.automatic);
                        auto serving = clusterFace(clusterRequest);
                        if (serving !is null)
                        {
                            const shaped = clusterGlyphs(serving, clusterRequest);
                            bool valid = shaped.length != 0;
                            foreach (g; shaped) valid &= g.glyph != 0;
                            if (valid)
                            {
                                result = inspectFace(serving, shaped[0].glyph);
                                result.shaped = true;
                                result.start = offset;
                                result.end = offset + cluster.slice.length;
                                result.advance = width;
                                foreach (g; shaped) result.glyphs ~= g.glyph;
                                return result;
                            }
                        }
                    }
                CellFace* face;
                uint glyph;
                foreach (position; 0 .. fallbacks_.length + 1)
                {
                    auto next = orderedFace(request, position);
                    if (auto gid = next.map.glyph(request.cp)) { face = next; glyph = gid; break; }
                }
                if (face is null) face = &faces_[FaceStyle.regular];
                result = inspectFace(face, glyph);
                result.start = offset;
                result.end = offset + cluster.slice.length;
                result.advance = width;
                result.glyphs = [glyph];
                return result;
            }
            pen += width;
            offset += cluster.slice.length;
        }
        return result;
    }

    private static void expandInspectionSource(ref GlyphInspection result,
        scope const(char)[] text) @safe pure nothrow @nogc
    {
        import sparkles.base.text.grapheme : byGraphemeCluster;
        const start = result.start, end = result.end;
        size_t at;
        foreach (grapheme; text.byGraphemeCluster)
        {
            const next = at + grapheme.slice.length;
            if (at < end && next > start)
            {
                if (at < result.start) result.start = at;
                if (next > result.end) result.end = next;
            }
            at = next;
        }
    }

    private GlyphInspection inspectFace(CellFace* face, uint glyph) @system
    {
        import sparkles.font.names : name;
        import sparkles.font.glyph_names : glyphName;
        GlyphInspection result;
        result.found = true;
        result.glyph = glyph;
        result.faceIndex = face.face.index;
        result.faceSerial = face.serial;
        result.ppem = face.ppem.numerator / cast(double) face.ppem.denominator;
        result.colour = face.colour;
        foreach (ref fallback; fallbacks_) if (face is &fallback) result.fallback = true;
        auto names = name(face.face);
        if (names.hasValue)
            foreach (id; [4, 6, 1])
            {
                foreach (record; names.value.records)
                    if (record.hasValue && record.value.nameID == id)
                    {
                        char[1024] storage;
                        auto decoded = record.value.decode(storage[]);
                        if (decoded.hasValue) { result.faceName = decoded.value.idup; break; }
                    }
                if (result.faceName.length) break;
            }
        const named = glyphName(face.face, glyph);
        if (named.hasValue && named.value.present) result.glyphName = named.value.text.idup;
        return result;
    }

    /// A run's extent in cells.
    Size measure(scope const(char)[] text) const => painter_.measure(text);

    // -------------------------------------------------------------------

    // The image `handle` as the painter draws it (`UVK23`, `UVK25`).
    package ImageOutcome resolveImage(ImageHandle handle, out uint slot, out Size size) @system
    {
        const data = registry_ is null ? null : registry_.lookup(handle);
        if (recorder_ !is null)
            recorder_.image(registry_, handle.index, handle.generation, data);
        if (lost_ || data is null || data.rgba.length == 0 || data.size.width <= 0
            || data.size.height <= 0)
            return ImageOutcome.missing;
        size = data.size;
        if (data.size.width > facts_.maxImageExtent || data.size.height > facts_.maxImageExtent)
            return ImageOutcome.tooLarge;

        size_t free = size_t.max;
        foreach (i, ref e; images_[])
        {
            if (e.registry is registry_ && e.handle == handle
                && e.generation == data.generation)
            {
                slot = cast(uint) i + 1;
                return ImageOutcome.drawn;
            }
            if (!e.handle.valid && free == size_t.max)
                free = i;
        }
        // Premultiplied, so filtering never mixes in a transparent texel's
        // colour (`UVK24`); in half floats where a texel is translucent, so
        // dividing its alpha back out on an sRGB target gives back its
        // colour, which bytes would round away at a small alpha. Opaque and
        // transparent texels premultiply exactly in bytes.
        const texels = hasTranslucentTexel(data.rgba) ? Texels.premultiplyHalf : Texels.premultiply;
        // An upload: within the frame's budget, unless it is the frame's
        // first, so an image larger than the whole budget still arrives.
        const bytes = ulong(data.size.width) * data.size.height * stagedTexelBytes(texels, 4);
        if (uploaded_ > 0 && uploaded_ + bytes > config_.uploadBudget)
            return ImageOutcome.deferred;
        if (frameError_ != VkResult.VK_SUCCESS)
            return ImageOutcome.missing;
        GpuImage image;
        auto made = GpuImage.create(image, *device_, *memory_, texels == Texels.premultiplyHalf
                ? VkFormat.VK_FORMAT_R16G16B16A16_SFLOAT : VkFormat.VK_FORMAT_R8G8B8A8_UNORM,
            VkExtent2D(data.size.width, data.size.height),
            VkImageUsageFlagBits.VK_IMAGE_USAGE_SAMPLED_BIT
            | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
        if (made.hasError)
        {
            frameError_ = made.error;
            return ImageOutcome.missing;
        }
        auto staged = uploads_.stage(slot_, image.handle, VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED,
            data.rgba, 4, VkOffset2D(0, 0), VkExtent2D(data.size.width, data.size.height), texels);
        if (staged.hasError)
        {
            image.destroy(*device_, *memory_);
            frameError_ = staged.error;
            return ImageOutcome.missing;
        }
        uploaded_ += bytes;
        ++imageUploads_;
        // Every return from here on is the image drawn from `slot`.
        scope (exit) if (tap_ !is null)
            tap_.upload(TapTexture.image, slot, data.size.width, data.size.height, 0, 0,
                data.size.width, data.size.height, 4, texels, data.rgba);

        // A replaced generation keeps its entry; the old image is retired.
        foreach (i, ref e; images_[])
            if (e.registry is registry_ && e.handle == handle)
            {
                retire(e.image);
                e = CachedImage(handle, data.generation, registry_, image);
                slot = cast(uint) i + 1;
                return ImageOutcome.drawn;
            }
        if (free == size_t.max)
        {
            free = images_.length;
            images_.put(CachedImage.init);
        }
        images_[][free] = CachedImage(handle, data.generation, registry_, image);
        slot = cast(uint) free + 1;
        return ImageOutcome.drawn;
    }

    // The serial of the latest frame that may reference what is released now.
    private ulong lastSerial() const => inFrame_ ? serial_ : serial_ - 1;

    private void retire(ref GpuImage image, bool namedBySets = true)
    {
        if (image.handle is null) return;
        if (namedBySets)
            ++viewEpoch_;
        retired_.put(Retired(image: image, needed: lastSerial));
        image = GpuImage.init;
    }

    // Destroys what no frame in flight may still read.
    private void destroyRetired() @system
    {
        size_t i;
        while (i < retired_.length)
        {
            const needed = retired_[][i].needed;
            bool safe = true;
            foreach (s; inFlight_[])
                if (s != 0 && s <= needed)
                    safe = false;
            if (!safe)
            {
                ++i;
                continue;
            }
            destroyRetired(retired_[][i]);
            auto all = retired_[];
            all[i] = all[$ - 1];
            retired_.popBack();
        }
    }

    private void destroyRetired(ref Retired r) @system
    {
        r.image.destroy(*device_, *memory_);
        if (r.framebuffer !is null)
            device_.destroyFramebuffer(device_.device, r.framebuffer, null);
    }

    // The cached images their registry no longer holds at the cached
    // generation — removed, or replaced — retired before a frame binds
    // anything, so the cache holds only what can still be drawn (`UVK23`).
    // A registry outlives the canvas (`images`), so the pointer is valid.
    private void evictGone() @system
    {
        foreach (ref e; images_[])
        {
            if (!e.handle.valid || e.registry is null)
                continue;
            const data = e.registry.lookup(e.handle);
            if (data !is null && data.rgba.length && data.generation == e.generation)
                continue;
            retire(e.image);
            e = CachedImage.init;
        }
    }

    private bool boundThisFrame(uint slot) const
    {
        foreach (ref run; painter_.runs)
            if (run.images.image == slot)
                return true;
        return false;
    }

    // Framebuffers of another format or extent belong to a target gone by.
    private void retireFramebuffersNotFor(ref const CanvasTarget target) @system
    {
        size_t i;
        while (i < framebuffers_.length)
        {
            auto f = framebuffers_[][i];
            if (f.format == target.format && f.extent == target.extent)
            {
                ++i;
                continue;
            }
            retired_.put(Retired(framebuffer: f.framebuffer, needed: lastSerial));
            auto all = framebuffers_[];
            all[i] = all[$ - 1];
            framebuffers_.popBack();
        }
    }

    // The framebuffer the target draws through: one imageless one per format
    // and extent where the device has them, else one per view.
    private VkResult framebufferFor(VkRenderPass pass, out VkFramebuffer framebuffer) @system
    {
        const imageless = facts_.imagelessFramebuffer;
        VkImageView view = imageless ? null : target_.view;
        foreach (ref f; framebuffers_[])
            if (f.view == view && f.format == target_.format && f.extent == target_.extent)
            {
                framebuffer = f.framebuffer;
                return VkResult.VK_SUCCESS;
            }
        auto format = target_.format;
        auto attachmentImage = vkInfo(VkFramebufferAttachmentImageInfo(
            usage: target_.usage,
            width: target_.extent.width,
            height: target_.extent.height,
            layerCount: 1,
            viewFormatCount: 1,
            pViewFormats: &format,
        ));
        auto attachments = vkInfo(VkFramebufferAttachmentsCreateInfo(
            attachmentImageInfoCount: 1,
            pAttachmentImageInfos: &attachmentImage,
        ));
        auto targetView = target_.view;
        auto info = vkInfo(VkFramebufferCreateInfo(
            pNext: imageless ? &attachments : null,
            flags: imageless ? VkFramebufferCreateFlagBits.VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT : 0,
            renderPass: pass,
            attachmentCount: 1,
            pAttachments: imageless ? null : &targetView,
            width: target_.extent.width,
            height: target_.extent.height,
            layers: 1,
        ));
        const r = device_.createFramebuffer(device_.device, &info, null, &framebuffer);
        if (r >= 0)
            framebuffers_.put(TargetFramebuffer(view, target_.format, target_.extent, framebuffer));
        return r;
    }

    // The current slot's sets stay for this frame unless an image view was
    // retired since they were written, or there are more than the cap; then
    // its pools reset and every set is written afresh.
    private void keepOrResetSlotSets() @system
    {
        if (slotEpoch_.length < config_.frameSlots)
        {
            foreach (_; slotEpoch_.length .. config_.frameSlots)
                slotEpoch_.put(ulong.max);
        }
        while (slotSets_.length < config_.frameSlots)
            slotSets_.put(UniqueBuffer!FrameSet.init);
        while (slotBound_.length < config_.frameSlots)
            slotBound_.put(0);
        const mine = slotSets_[slot_].length;
        const bound = slotBound_[][slot_];
        slotBound_[][slot_] = 0;
        // Past the cap the slot starts over only once it holds twice what its
        // last frame bound: a scene that keeps changing what it binds stays
        // bounded, and a steady one, however large, keeps its sets.
        if (slotEpoch_[][slot_] == viewEpoch_ && (mine < setsPerSlotCap || mine < 2 * bound))
            return;
        foreach (ref p; pools_[])
            if (p.slot == slot_)
            {
                device_.resetDescriptorPool(device_.device, p.pool, 0);
                p.used = 0;
            }
        slotSets_[slot_].clear();
        slotEpoch_[][slot_] = viewEpoch_;
        ++descriptorResets_;
    }

    // The descriptor set binding `images` on the current slot: the one an
    // earlier frame wrote, or a new one.
    private VkResult setFor(in BoundImages images, out VkDescriptorSet set) @system
    {
        foreach (ref s; slotSets_[slot_][])
            if (s.images == images)
            {
                if (s.boundIn != serial_)
                {
                    s.boundIn = serial_;
                    ++slotBound_[][slot_];
                }
                set = s.set;
                return VkResult.VK_SUCCESS;
            }
        SlotPool* pool;
        foreach (ref p; pools_[])
            if (p.slot == slot_ && p.used < setsPerPool)
            {
                pool = &p;
                break;
            }
        if (pool is null)
        {
            VkDescriptorPoolSize[2] sizes = [
                VkDescriptorPoolSize(VkDescriptorType.VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
                    3 * setsPerPool),
                VkDescriptorPoolSize(VkDescriptorType.VK_DESCRIPTOR_TYPE_SAMPLER,
                    2 * setsPerPool),
            ];
            auto info = vkInfo(VkDescriptorPoolCreateInfo(maxSets: setsPerPool,
                poolSizeCount: sizes.length, pPoolSizes: sizes.ptr));
            VkDescriptorPool made;
            const r = device_.createDescriptorPool(device_.device, &info, null, &made);
            if (r < 0)
                return r;
            pools_.put(SlotPool(slot_, made, 0));
            pool = &pools_[][$ - 1];
        }
        auto layout = pipelines_.setLayout;
        auto allocate = vkInfo(VkDescriptorSetAllocateInfo(descriptorPool: pool.pool,
            descriptorSetCount: 1, pSetLayouts: &layout));
        const r = device_.allocateDescriptorSets(device_.device, &allocate, &set);
        if (r < 0)
            return r;
        ++pool.used;

        VkDescriptorImageInfo[5] infos;
        // A run binds at most one page of each sheet; the placeholder stands in for none.
        infos[0] = sampled(images.coveragePage == 0 ? placeholder_.view
            : images.coveragePage & directCoverageFlag ? geometryImages_[][slot_].view
            : atlasImages_[0][][images.coveragePage - 1].view);
        infos[1] = sampled(images.colourPage == 0 ? placeholder_.view
            : atlasImages_[1][][images.colourPage - 1].view);
        infos[2] = sampled(images.image == 0 ? placeholder_.view
            : images_[][images.image - 1].image.view);
        infos[3] = VkDescriptorImageInfo(sampler: pipelines_.nearest);
        infos[4] = VkDescriptorImageInfo(sampler: pipelines_.linear);
        VkWriteDescriptorSet[5] writes;
        static immutable uint[5] bindingOf = [Binding.coverage, Binding.colour, Binding.image,
            Binding.nearest, Binding.linear];
        foreach (i; 0 .. 5)
            writes[i] = vkInfo(VkWriteDescriptorSet(dstSet: set, dstBinding: bindingOf[i],
                descriptorCount: 1,
                descriptorType: i < 3 ? VkDescriptorType.VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE
                    : VkDescriptorType.VK_DESCRIPTOR_TYPE_SAMPLER,
                pImageInfo: &infos[i]));
        device_.updateDescriptorSets(device_.device, writes.length, writes.ptr, 0, null);
        slotSets_[slot_].put(FrameSet(images, set, serial_));
        ++slotBound_[][slot_];
        ++descriptorWrites_;
        return VkResult.VK_SUCCESS;
    }

    private bool prepareCoveragePipeline() @system
    {
        if (!geometryImages_.length) geometryImages_.length = config_.frameSlots;
        if (geometryImages_[][slot_].handle is null)
        {
            const made = GpuImage.create(geometryImages_[][slot_], *device_, *memory_,
                VkFormat.VK_FORMAT_R32G32B32A32_SFLOAT, VkExtent2D(512, 256),
                VkImageUsageFlagBits.VK_IMAGE_USAGE_SAMPLED_BIT | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_DST_BIT);
            if (made.hasError)
            {
                if (made.error == VkResult.VK_ERROR_DEVICE_LOST) frameError_ = made.error;
                return false;
            }
        }
        if (!coveragePipelinesReady_)
        {
            const made = Pipelines.create(coveragePipelines_, *device_, facts_,
                modernShaders ? vertex13 : vertex11, modernShaders ? coverage13 : coverage11,
                PipelinePurpose.coverageGlyph);
            if (made.hasError)
            {
                if (made.error == VkResult.VK_ERROR_DEVICE_LOST) frameError_ = made.error;
                return false;
            }
            coveragePipelinesReady_ = true;
        }
        const pipeline = coveragePipelines_.forFormat(*device_, target_.format);
        if (pipeline.hasError && pipeline.error == VkResult.VK_ERROR_DEVICE_LOST)
            frameError_ = pipeline.error;
        return pipeline.hasValue;
    }

    private bool modernShaders() const @safe pure nothrow @nogc
        => facts_.spirv16 && !config_.baselineShaders;

    private VkResult stageGeometry() @system
    {
        if (!geometryEdges_.length) return VkResult.VK_SUCCESS;
        const rows = (geometryEdges_.length + 511) / 512;
        geometryEdges_.length = rows * 512;
        const bytes = geometryEdges_.length * vec4.sizeof;
        const pixels = (cast(const(ubyte)*)geometryEdges_[].ptr)[0 .. bytes];
        // Each slot is fenced before reuse. Geometry is frame-local, so the
        // previous contents may be discarded without an upload shadow copy.
        if (tap_ !is null)
            tap_.upload(TapTexture.geometry, slot_, 512, cast(uint) rows, 0, 0, 512, cast(uint) rows, 16,
                Texels.asGiven, pixels);
        const staged = uploads_.stage(slot_, geometryImages_[][slot_].handle,
            VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED, pixels, 16, VkOffset2D(0, 0),
            VkExtent2D(512, cast(uint)rows));
        if (!staged.hasError) ++imageUploads_;
        return staged.hasError ? staged.error : VkResult.VK_SUCCESS;
    }

    private static VkDescriptorImageInfo sampled(VkImageView view)
        => VkDescriptorImageInfo(imageView: view,
            imageLayout: VkImageLayout.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);

    private void beginPass(VkRenderPass pass, VkFramebuffer framebuffer) @system
    {
        VkClearValue clear;
        const srgb = isSrgb(target_.format);
        float channel(ubyte c) => srgb ? srgbToLinear(c / 255.0f) : c / 255.0f;
        clear.color.float32 = target_.transparent ? [0.0f, 0, 0, 0]
            : [channel(ground_.r), channel(ground_.g), channel(ground_.b), 1.0f];
        const area = VkRect2D(VkOffset2D(0, 0), drawnExtent(target_));
        if (pass is null)
        {
            auto colour = vkInfo(VkRenderingAttachmentInfo(
                imageView: target_.view,
                imageLayout: VkImageLayout.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                loadOp: VkAttachmentLoadOp.VK_ATTACHMENT_LOAD_OP_CLEAR,
                storeOp: VkAttachmentStoreOp.VK_ATTACHMENT_STORE_OP_STORE,
                clearValue: clear,
            ));
            auto rendering = vkInfo(VkRenderingInfo(renderArea: area, layerCount: 1,
                colorAttachmentCount: 1, pColorAttachments: &colour));
            if (device_.cmdBeginRendering !is null)
                device_.cmdBeginRendering(commands_, &rendering);
            else
                device_.cmdBeginRenderingKHR(commands_, &rendering);
            return;
        }
        auto view = target_.view;
        auto attached = vkInfo(VkRenderPassAttachmentBeginInfo(attachmentCount: 1,
            pAttachments: &view));
        auto info = vkInfo(VkRenderPassBeginInfo(
            pNext: facts_.imagelessFramebuffer ? &attached : null,
            renderPass: pass,
            framebuffer: framebuffer,
            renderArea: area,
            clearValueCount: 1,
            pClearValues: &clear,
        ));
        device_.cmdBeginRenderPass(commands_, &info, VkSubpassContents.VK_SUBPASS_CONTENTS_INLINE);
    }

    // A dynamic rendering of `view` over the frame's drawn extent: cleared to
    // transparent, or loading what is there.
    private void beginRenderingOn(VkImageView view, VkExtent2D extent, bool clear) @system
    {
        VkClearValue transparent;
        auto colour = vkInfo(VkRenderingAttachmentInfo(
            imageView: view,
            imageLayout: VkImageLayout.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            loadOp: clear ? VkAttachmentLoadOp.VK_ATTACHMENT_LOAD_OP_CLEAR
                : VkAttachmentLoadOp.VK_ATTACHMENT_LOAD_OP_LOAD,
            storeOp: VkAttachmentStoreOp.VK_ATTACHMENT_STORE_OP_STORE,
            clearValue: transparent,
        ));
        auto rendering = vkInfo(VkRenderingInfo(renderArea: VkRect2D(VkOffset2D(0, 0), extent),
            layerCount: 1, colorAttachmentCount: 1, pColorAttachments: &colour));
        if (device_.cmdBeginRendering !is null)
            device_.cmdBeginRendering(commands_, &rendering);
        else
            device_.cmdBeginRenderingKHR(commands_, &rendering);
    }

    private void endPass() @system
    {
        if (!facts_.dynamicRendering)
            device_.cmdEndRenderPass(commands_);
        else if (device_.cmdEndRendering !is null)
            device_.cmdEndRendering(commands_);
        else
            device_.cmdEndRenderingKHR(commands_);
    }

    // Abandons the frame for `r`: a lost device stays lost; exhausted memory
    // releases the caches, so the next frame starts from less (`UVK34`).
    private VkExpected!T fail(T)(VkResult r) @system
    {
        uploads_.discard();
        placeholderStaged_ = false;
        // The discarding above may drop atlas uploads `stageAtlas` staged
        // this frame; the atlas must not keep believing they landed.
        atlas_.markUnstaged();
        if (r == VkResult.VK_ERROR_DEVICE_LOST)
            lost_ = true;
        else if (r == VkResult.VK_ERROR_OUT_OF_DEVICE_MEMORY
            || r == VkResult.VK_ERROR_OUT_OF_HOST_MEMORY)
        {
            // Nothing of this frame will be submitted. Retire every cache,
            // including replacement atlas images from the failed upload.
            releaseCaches();
        }
        return err!T(r);
    }
}

/// The stage and access that read an image in `layout` after the canvas.
private void readersOf(VkImageLayout layout, out VkPipelineStageFlags stage,
    out VkAccessFlags access) @safe pure nothrow @nogc
{
    with (VkImageLayout) switch (layout)
    {
        case VK_IMAGE_LAYOUT_PRESENT_SRC_KHR:
            stage = VkPipelineStageFlagBits.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT;
            access = 0;
            break;
        case VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL:
            stage = VkPipelineStageFlagBits.VK_PIPELINE_STAGE_TRANSFER_BIT;
            access = VkAccessFlagBits.VK_ACCESS_TRANSFER_READ_BIT;
            break;
        case VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL:
            stage = VkPipelineStageFlagBits.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
            access = VkAccessFlagBits.VK_ACCESS_SHADER_READ_BIT;
            break;
        default:
            stage = VkPipelineStageFlagBits.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
            access = VkAccessFlagBits.VK_ACCESS_MEMORY_READ_BIT
                | VkAccessFlagBits.VK_ACCESS_MEMORY_WRITE_BIT;
            break;
    }
}

// `UVK1`: a canvas, with every optional method, so the interpreter hands it
// every operation.
static assert(isCanvas!(VulkanCanvas!DeviceMemoryBackend));
static foreach (method; ["textRunIn", "rule", "scrollbar", "fillSpan", "image", "pushClip", "popClip",
        "pushShift", "popShift", "pushEffect", "popEffect"])
    static assert(__traits(hasMember, VulkanCanvas!DeviceMemoryBackend, method));

// The cell font as the canvas draws with it: the bytes it borrows, the face,
// its character map, and the instance at the cell size.
private struct CellFace
{
    import sparkles.font : CharMap, Face, Instance, LightHints, Ppem;

    const(ubyte)[] bytes;
    Face face;
    CharMap map;
    Instance inst;
    Ppem ppem;
    uint serial; // the atlas's key for this face
    bool colour; // it has colour forms (`COLR`, `CBDT`, `sbix`): asked for them first
    LightHints hints; // its light-hinting metrics at `ppem`
    ulong contentHash; // of `bytes`, taken while they are known to live
    private HintScratch scratch;

    // Whether these bytes are `was`'s, so its glyphs are this face's: the
    // same identity and, at other storage, equal byte for byte. The identity
    // samples a large face (`contentHashOf`), so only the comparison tells
    // apart two same-length faces that differ where it does not look; it
    // runs only where the identity agrees and the storage differs. Asked
    // only while both bytes live: in the call that rebinds `was`.
    bool sameBytes(in CellFace was) const @safe pure nothrow @nogc
        => was.bytes.length && bytes.length == was.bytes.length && contentHash == was.contentHash
            && (bytes.ptr is was.bytes.ptr || bytes == was.bytes);

    // `bytes` at `ppem`, or `CellFace.init` when they hold no usable face.
    static CellFace open(const(ubyte)[] bytes, Ppem size, uint index = 0,
        scope const(UserCoordinate)[] coordinates = null, CellFace* previous = null,
        ulong knownHash = 0) @system
    {
        import sparkles.font : charMap, fontOk, instance, InstanceSize, openFace;

        if (!bytes.length)
            return CellFace.init;
        const reusable = previous !is null && previous.bytes.ptr == bytes.ptr
            && previous.bytes.length == bytes.length && previous.face.index == index
            && (!knownHash || previous.contentHash == knownHash);
        auto face = reusable ? fontOk(previous.face) : openFace(bytes, index);
        if (face.hasError)
            return CellFace.init;
        auto map = charMap(face.value);
        if (map.hasError)
            return CellFace.init;
        auto inst = instance(face.value, InstanceSize.pixels(size), coordinates);
        if (inst.hasError)
            return CellFace.init;
        import sparkles.font : lightHints, OutlinePoint, OutlineSegment, OutlineWorkspace;

        auto scratch = reusable ? previous.scratch : HintScratch.init;
        scratch.reserve();
        auto ws = scratch.workspace();
        const hints = lightHints(inst.value, map.value, size, scratch.segments, ws);
        auto opened = CellFace(bytes, face.value, map.value, inst.value, size, 0,
            hasColourGlyphs(face.value), hints);
        opened.contentHash = reusable ? previous.contentHash : knownHash ? knownHash : contentHashOf(bytes);
        opened.scratch = scratch;
        return opened;
    }
}

/**
The coordinate that instances `face` bold on its weight axis: `wght` 700, or
the axis's heaviest where that is lighter. False — `wght` left untouched —
where the face has no weight axis, or none heavier than its default.
*/
bool boldOnWeightAxis(scope const Face face, out UserCoordinate weight)
    @safe pure nothrow @nogc
{
    enum int bold = 700 << 16; // 16.16, as `fvar` records its axes
    foreach (a; axes(face))
    {
        if (a.hasError)
            return false;
        const v = a.value;
        if (v.axisTag != Tag("wght"))
            continue;
        const target = bold < v.maxValue ? bold : v.maxValue;
        if (target <= v.defaultValue)
            return false;
        weight = UserCoordinate(Tag("wght"), target);
        return true;
    }
    return false;
}

///
@("ui_vulkan.canvas.boldOnWeightAxis")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.font : openFace, Tag;

    const dir = environment.get("SPARKLES_FONTS_PATH");
    assert(dir !is null, "SPARKLES_FONTS_PATH is unset: run inside `nix develop`");
    UserCoordinate w;
    // Noto Sans ships variable (wght 100–900): bold is its 700 instance.
    const variable = cast(const(ubyte)[]) read(dir.buildPath("NotoSans.ttf"));
    assert(boldOnWeightAxis(openFace(variable).value, w));
    assert(w.tag == Tag("wght") && w.value == 700 << 16);
    // A static face has no axis to instance.
    const fixed = cast(const(ubyte)[]) read(dir.buildPath("Roboto-Regular.ttf"));
    assert(!boldOnWeightAxis(openFace(fixed).value, w));
}

private struct HintScratch
{
    import sparkles.font : OutlinePoint, OutlineSegment, OutlineWorkspace;
    OutlineSegment[] segments;
    OutlinePoint[] points;
    bool[] onCurve;
    ushort[] ends;
    uint[] numbers;
    int[] dx, dy;
    int[2][] referenced;

    void reserve() @safe nothrow
    {
        if (segments.length)
            return;
        segments = new OutlineSegment[4096];
        points = new OutlinePoint[4096];
        onCurve = new bool[4096];
        ends = new ushort[1024];
        numbers = new uint[4096];
        dx = new int[4096];
        dy = new int[4096];
        referenced = new int[2][4096];
    }

    OutlineWorkspace workspace() @safe pure nothrow @nogc
        => OutlineWorkspace(points, onCurve, ends, numbers, dx, dy, referenced);
}

/// Rebinding only coordinates reuses byte identity and decoding scratch.
@("ui_vulkan.canvas.specimenPreparedFaceReusesScratch")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.font : Tag;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const bytes = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    const size = Ppem.fromInteger(24).value;
    auto initial = CellFace.open(bytes, size);
    assert(initial.bytes.length);
    auto changed = CellFace.open(bytes, size, 0,
        [UserCoordinate(Tag("wght"), 900 << 16)], &initial);
    assert(changed.bytes.ptr == initial.bytes.ptr);
    assert(changed.contentHash == initial.contentHash);
    assert(changed.scratch.segments.ptr == initial.scratch.segments.ptr);
    assert(changed.inst.coords != initial.inst.coords);
    assert(!CellFace.open(bytes, size, uint.max).bytes.length);
}

/// Large forward/reverse size sweeps retain the complete mixed prepared and
/// synchronous run, including the lowercase continuation from the specimen.
@("ui_vulkan.canvas.largeSizeSweepPreservesEveryGlyph")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.font.cluster_shaping : ClusterDirection;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const latin = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    const glag = cast(const(ubyte)[]) read(buildPath(root, "NotoSansGlagolitic-Regular.otf"));
    foreach (workers; [1u, 2u, 4u])
    {
        VulkanCanvas!DeviceMemoryBackend canvas;
        scope (exit)
        {
            canvas.atlas_.stopPreparation();
            foreach (ref slot; canvas.shapers_) slot.release();
        }
        assert(canvas.cellFont(latin, 24, TextMetrics(ascent: 18)));
        uint[11] cps = [0x2C00, 0x2C01, 0x2C02, 0x2C03, 0x2C04, ' ',
            0x2C30, 0x2C31, 0x2C32, 0x2C33, 0x2C34];
        foreach (step; 0 .. 258)
        {
            const px = cast(uint)(step < 129 ? 256 + step : 513 - step);
            // This is the atlas reset performed by beginFrame, without a GPU.
            if (canvas.atlas_.overflowed) canvas.atlas_.reset();
            canvas.atlas_.beginFrame();
            const size = Ppem.fromInteger(px).value;
            FallbackFace[1] extras = [FallbackFace(glag, size)];
            assert(canvas.specimenFont(latin, 0, size, null, TextMetrics(ascent: px),
                0, 0, null, null, null, extras[]));
            assert(canvas.beginSpecimen(px, px * 2));
            canvas.beginGlyphPreparation(workers);

            GlyphQuad[64] quads;
            size_t count;
            double[2] measured;
            foreach (run; 0 .. 2)
                assert(canvas.resolveCluster(ClusterRequest(cps[run == 0 ? 0 : 6 .. run == 0 ? 5 : 11],
                    GlyphRequest(cps[run == 0 ? 0 : 6]), &measured[run], true,
                    ClusterDirection.ltr), quads[], count) == GlyphOutcome.drawn);
            canvas.finishGlyphPreparation();
            foreach (run; 0 .. 2)
            {
                double drawn;
                const outcome = canvas.resolveCluster(ClusterRequest(cps[run == 0 ? 0 : 6 .. run == 0 ? 5 : 11],
                    GlyphRequest(cps[run == 0 ? 0 : 6]), &drawn, false,
                    ClusterDirection.ltr), quads[], count);
                import std.conv : text;
                assert(outcome == GlyphOutcome.drawn && count == 5 && measured[run] == drawn,
                    text("size ", px, ", run ", run, ": ", outcome, ", glyphs ", count,
                        ", advances ", measured[run], " / ", drawn));
            }
            canvas.endSpecimen();

        }
    }
}

/// Script fallbacks beyond the former eight-face limit shape normally.
@("ui_vulkan.canvas.resolvedDirectionMirrorsBrackets")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.font.cluster_shaping : ClusterDirection, ClusterGlyph, shapeCluster;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const latin = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    VulkanCanvas!DeviceMemoryBackend canvas;
    scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
    assert(canvas.cellFont(latin, 24, TextMetrics(ascent: 18)));
    auto face = &canvas.faces_[FaceStyle.regular];
    auto shaper = canvas.shaperFor(face);
    assert(shaper !is null);
    ClusterGlyph[64] glyphs;
    assert(shapeCluster(shaper, "(", 24, 1, glyphs[], ClusterDirection.ltr) == 1);
    assert(glyphs[0].glyph == face.map.glyph('('));
    assert(shapeCluster(shaper, "(", 24, 1, glyphs[], ClusterDirection.rtl) == 1);
    assert(glyphs[0].glyph == face.map.glyph(')'), "RTL mirroring belongs to shaping");
}

/// Script fallbacks beyond the former eight-face limit shape normally.
@("ui_vulkan.canvas.textPresentationPrefersOutlineFallback")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const latin = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    const emoji = cast(const(ubyte)[]) read(buildPath(root, "NotoColorEmoji.ttf"));
    const symbols = cast(const(ubyte)[]) read(buildPath(root, "DejaVuSansMono.ttf"));
    const size = Ppem.fromInteger(24).value;
    VulkanCanvas!DeviceMemoryBackend canvas;
    scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
    assert(canvas.cellFont(latin, 24, TextMetrics(ascent: 18)));
    FallbackFace[2] extras = [FallbackFace(emoji, size), FallbackFace(symbols, size)];
    assert(canvas.specimenFont(latin, 0, size, null, TextMetrics(ascent: 18),
        0, 0, null, null, null, extras[]));
    assert(canvas.beginSpecimen(14, 30));
    scope (exit) canvas.endSpecimen();
    assert(!canvas.orderedFace(GlyphRequest(0x2764), 1).colour);
    assert(canvas.orderedFace(GlyphRequest(0x2764, FaceStyle.regular, true), 0).colour);
    uint[2] text = [0x2764, 0xFE0E];
    GlyphQuad[64] quads;
    size_t count;
    double advance;
    assert(canvas.resolveCluster(ClusterRequest(text[], GlyphRequest(0x2764), &advance, true),
        quads[], count) == GlyphOutcome.drawn);
    assert(advance > 0);
}

/// Script fallbacks beyond the former eight-face limit shape normally.
@("ui_vulkan.canvas.specimenScriptFallbackBeyondEightFaces")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const latin = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    const arabic = cast(const(ubyte)[]) read(buildPath(root, "NotoSansArabic.ttf"));
    const size = Ppem.fromInteger(24).value;
    VulkanCanvas!DeviceMemoryBackend canvas;
    scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
    assert(canvas.cellFont(latin, 24, TextMetrics(ascent: 18)));
    FallbackFace[9] extras;
    foreach (ref extra; extras[]) extra = FallbackFace(latin, size);
    extras[$ - 1] = FallbackFace(arabic, size);
    assert(canvas.specimenFont(latin, 0, size, null, TextMetrics(ascent: 18),
        0, 0, null, null, null, extras[]));
    assert(canvas.beginSpecimen(14, 30));
    scope (exit) canvas.endSpecimen();
    uint[4] text = [0x0633, 0x0644, 0x0627, 0x0645];
    GlyphQuad[64] quads;
    size_t count;
    double advance;
    assert(canvas.resolveCluster(ClusterRequest(text[], GlyphRequest(0x0633), &advance, true),
        quads[], count) == GlyphOutcome.drawn);
    assert(advance > 0);
    uint[2] variation = ['a', 0xE0100];
    assert(canvas.resolveCluster(ClusterRequest(variation[], GlyphRequest('a'), &advance, true),
        quads[], count) == GlyphOutcome.drawn,
        "supplementary variation selectors do not require standalone glyphs");
}

/// Inspection reuses the rendering face order and cached clusters, including
/// RTL fallbacks and missing glyphs, without touching raster or atlas state.
@("ui_vulkan.canvas.inspectionReportsServingFaceAndSource")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const latin = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    const glag = cast(const(ubyte)[]) read(buildPath(root, "NotoSansGlagolitic-Regular.otf"));
    const arabic = cast(const(ubyte)[]) read(buildPath(root, "NotoSansArabic.ttf"));
    const size = Ppem.fromInteger(24).value;
    VulkanCanvas!DeviceMemoryBackend canvas;
    scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
    assert(canvas.cellFont(latin, 24, TextMetrics(ascent: 18)));
    FallbackFace[2] extras = [FallbackFace(glag, size), FallbackFace(arabic, size)];
    assert(canvas.specimenFont(latin, 0, size, null, TextMetrics(ascent: 18),
        0, 0, null, null, null, extras[]));
    assert(canvas.beginSpecimen(14, 30));
    scope (exit) canvas.endSpecimen();
    const a = canvas.inspectTextPx("ab", 0);
    assert(a.found && a.shaped && !a.fallback && a.glyph
        && a.start == 0 && a.end == 1 && a.advance > 0);
    const b = canvas.inspectTextPx("ab", a.advance + 0.01);
    assert(b.found && b.start == 1 && b.end == 2 && b.glyph != a.glyph);
    const combining = canvas.inspectTextPx("q\u0301", 0);
    assert(combining.found && combining.start == 0 && combining.end == 3
        && combining.glyphs.length == 2, "zero-advance marks remain inspectable with their base");
    const historic = canvas.inspectTextPx("ⰀⰁ", 0);
    assert(historic.found && historic.fallback && historic.faceName.canFind("Glagolitic")
        && historic.start == 0 && historic.end == 3 && historic.faceSerial != a.faceSerial);
    const rtl = canvas.inspectTextPx("سلام", 0, false, false, ClusterDirection.rtl);
    assert(rtl.found && rtl.fallback && rtl.faceName.canFind("Arabic")
        && rtl.start < rtl.end && rtl.end <= "سلام".length);
    assert(!canvas.inspectTextPx("ab", -1).found && !canvas.inspectTextPx("ab", 1000).found);
    canvas.specimenTextRendering(TextRendering(shaping: false));
    const grid = canvas.inspectTextPx("Ⰰ", 0);
    assert(grid.found && !grid.shaped && grid.fallback && grid.glyph == historic.glyph);
    const missing = canvas.inspectTextPx("\U0010FFFF", 0);
    assert(missing.found && !missing.glyph && !missing.fallback);
    assert(canvas.atlas_.length == 0, "inspection never requests raster tiles");
}

/// Measurement and painting share runs, while coordinate changes select fresh data.
@("ui_vulkan.canvas.preparedRunsFollowFontInstance")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.font : Tag;
    const bytes = cast(const(ubyte)[]) read(buildPath(environment.get("SPARKLES_FONTS_PATH"), "NotoSans.ttf"));
    VulkanCanvas!DeviceMemoryBackend canvas;
    scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
    const size = Ppem.fromInteger(24).value;
    assert(canvas.cellFont(bytes, 24, TextMetrics(ascent: 18)));
    uint[3] text = ['a', 'b', 'c'];
    double advance;
    GlyphQuad[64] quads;
    size_t count;
    auto request = ClusterRequest(text[], GlyphRequest('a'), &advance, true);
    assert(canvas.resolveCluster(request, quads[], count) == GlyphOutcome.drawn);
    const measured = advance;
    assert(measured > 0 && canvas.preparedRuns_.misses == 1);
    request.measureOnly = false;
    assert(canvas.resolveCluster(request, quads[], count) == GlyphOutcome.drawn);
    assert(advance == measured && count == 3 && canvas.preparedRuns_.hits == 1);
    assert(canvas.specimenFont(bytes, 0, size, [UserCoordinate(Tag("wght"), 900 << 16)],
        TextMetrics(ascent: 18)));
    assert(canvas.beginSpecimen(14, 30));
    request.measureOnly = true;
    assert(canvas.resolveCluster(request, quads[], count) == GlyphOutcome.drawn);
    assert(canvas.preparedRuns_.misses == 2 && advance != measured);
    canvas.endSpecimen();
    assert(canvas.resolveCluster(request, quads[], count) == GlyphOutcome.drawn);
    assert(advance == measured && canvas.preparedRuns_.hits == 2);
}

/// Independent preview scopes restore the interface binding, even after failure.
@("ui_vulkan.canvas.specimenScopeRestoresInterface")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    const root = environment.get("SPARKLES_FONTS_PATH");
    assert(root.length, "SPARKLES_FONTS_PATH is required");
    const bytes = cast(const(ubyte)[]) read(buildPath(root, "NotoSans.ttf"));
    VulkanCanvas!DeviceMemoryBackend canvas;
    assert(canvas.cellFont(bytes, 18, TextMetrics(ascent: 14)));
    assert(!canvas.beginSpecimen(10, 24));
    canvas.endSpecimen();
    assert(canvas.specimenFont(bytes, 0, Ppem.fromInteger(30).value, null,
        TextMetrics(ascent: 23)));
    auto previewRendering = TextRendering.init;
    previewRendering.contrast = 0.8f;
    previewRendering.hinting = Hinting.none;
    canvas.specimenTextRendering(previewRendering);
    assert(canvas.beginSpecimen(17, 40));
    assert(!canvas.beginSpecimen(17, 40));
    assert(canvas.faces_[0].ppem == Ppem.fromInteger(30).value);
    assert(canvas.painter_.metrics.cellW == 17 && canvas.textMetrics_.ascent == 23);
    assert(canvas.textRendering == previewRendering);
    canvas.endSpecimen();
    assert(canvas.faces_[0].ppem == Ppem.fromInteger(18).value);
    assert(canvas.textMetrics_.ascent == 14 && canvas.painter_.metrics.cellW == 1);
    assert(canvas.textRendering == TextRendering.init);
}

// The straight RGBA of a run's colour as the bytes colour layers take for
// the foreground.
private Colour foregroundOf(vec4 c) @safe pure nothrow @nogc
{
    static ubyte b(float x) => cast(ubyte)(x <= 0 ? 0 : x >= 1 ? 255 : x * 255 + 0.5f);
    return Colour(b(c.x), b(c.y), b(c.z), b(c.w));
}

/*
Whether a run shaped in `direction` comes out right to left: `rtl` does,
`ltr` does not, and `automatic` does where the shaper's guess is — the
direction of the script of the run's first scalar whose script is not
common, inherited or unknown (`shapeCluster` leaves both to HarfBuzz), right
to left for a script whose letters are (bidi class `R`, `AL` or `AN`). A
run led by a left-to-right mark (common) is the Arabic after it, shaped
right to left, so spaced right to left too.
*/
package bool shapedRightToLeft(scope const(uint)[] cps, ClusterDirection direction)
    @safe pure nothrow @nogc
{
    import sparkles.base.text.unicode_tables : BidiClass, bidiClass, script, Script;

    if (direction != ClusterDirection.automatic)
        return direction == ClusterDirection.rtl;
    foreach (cp; cps)
    {
        const sc = script(cast(dchar) cp);
        if (sc == Script.Zyyy || sc == Script.Zinh || sc == Script.Zzzz)
            continue;
        const cls = bidiClass(cast(dchar) cp);
        return cls == BidiClass.R || cls == BidiClass.AL || cls == BidiClass.AN;
    }
    return false;
}

/// An automatic run is spaced in the direction the shaper guesses for it.
@("ui_vulkan.canvas.shapedRightToLeft")
@safe pure nothrow @nogc unittest
{
    static immutable uint[3] lrmArabic = [0x200E, 0x0633, 0x0644];
    static immutable uint[3] latin = [0x200F, 'a', 0x0633];
    static immutable uint[2] marks = [0x0301, 0x05D0]; // inherited, then Hebrew
    assert(shapedRightToLeft(lrmArabic[], ClusterDirection.automatic));
    assert(!shapedRightToLeft(latin[], ClusterDirection.automatic));
    assert(shapedRightToLeft(marks[], ClusterDirection.automatic));
    assert(!shapedRightToLeft(lrmArabic[], ClusterDirection.ltr));
    assert(shapedRightToLeft(latin[], ClusterDirection.rtl));
}

/*
Letter spacing laid into a shaped run (`ClusterRequest.spacing`): the
pixels the pen moves before each of `glyphs` (visual order, as shaped;
their `cluster` offsets index `text`, the UTF-8 shaped) into `gaps[i]`,
and after the last into `gaps[glyphs.length]`, so every grapheme of `text`
is followed by `spacing` in the run's direction — what a layout counting
`spacing` per grapheme measured. A glyph cluster holding several graphemes
(a ligature, or what the shaper merged) takes all their spacing after it:
glyphs are not split. Left to right the spacing follows a cluster's last
glyph; right to left (`rtl`) it precedes its first, the cluster's logical
end. The glyphs themselves are the unspaced run's, so Arabic stays joined.
*/
package void letterSpacingGaps(G)(scope const(G)[] glyphs, scope const(char)[] text, double spacing,
    bool rtl, scope double[] gaps)
in (gaps.length == glyphs.length + 1)
{
    import sparkles.base.text.grapheme : byGraphemeCluster;

    gaps[] = 0;
    if (spacing == 0)
        return;
    uint[maxClusterQuads] starts; // each grapheme's first byte
    size_t graphemes;
    uint at;
    foreach (c; byGraphemeCluster(text))
    {
        if (graphemes < starts.length)
            starts[graphemes++] = at;
        at += cast(uint) c.slice.length;
    }
    if (!glyphs.length)
    {
        // Shaped to nothing (scalars the shaper deleted): still graphemes.
        gaps[0] = graphemes * spacing;
        return;
    }
    // The grapheme a glyph belongs to: the last that starts at or before
    // its cluster. Shaping by monotone characters gives a mark it could not
    // compose a cluster of its own, inside its base's grapheme, so glyphs
    // group by grapheme, not by cluster.
    size_t graphemeOf(uint cluster)
    {
        size_t m;
        while (m + 1 < graphemes && starts[m + 1] <= cluster)
            ++m;
        return m;
    }
    // The first grapheme with a glyph also carries any before it the
    // shaper left no glyph (a hidden leading scalar).
    size_t lowest = graphemes;
    foreach (ref g; glyphs)
    {
        const n = graphemeOf(g.cluster);
        lowest = n < lowest ? n : lowest;
    }
    size_t i;
    while (i < glyphs.length)
    {
        const here = graphemeOf(glyphs[i].cluster);
        size_t j = i + 1;
        while (j < glyphs.length && graphemeOf(glyphs[j].cluster) == here)
            ++j;
        bool seen; // a grapheme split around another (reordered marks) counts once
        foreach (ref g; glyphs[0 .. i])
            seen |= graphemeOf(g.cluster) == here;
        if (!seen)
        {
            // The graphemes from this one to the next any glyph starts:
            // a ligature's own and those it swallowed.
            size_t next = graphemes;
            foreach (ref g; glyphs)
            {
                const n = graphemeOf(g.cluster);
                if (n > here && n < next)
                    next = n;
            }
            const from = here == lowest ? 0 : here;
            gaps[rtl ? i : j] += (next - from) * spacing;
        }
        i = j;
    }
}

/// Spacing follows each grapheme in the run's direction; a ligature
/// carries its graphemes' spacing whole, a base and its mark one.
@("ui_vulkan.canvas.letterSpacingGaps.directions")
@safe pure nothrow @nogc unittest
{
    static struct G { uint cluster; }
    double[4] gaps;
    // "abc" as three glyphs: spacing after each, left to right.
    letterSpacingGaps([G(0), G(1), G(2)], "abc", 2, false, gaps[]);
    assert(gaps == [0, 2, 2, 2]);
    // Right to left the glyphs come in visual order, the first letter last:
    // its spacing is on its left, the run's logical end at its left edge.
    letterSpacingGaps([G(2), G(1), G(0)], "abc", 2, true, gaps[]);
    assert(gaps == [2, 2, 2, 0]);
    // A ligature of "fi" before "x": both graphemes' spacing after it.
    double[3] two;
    letterSpacingGaps([G(0), G(2)], "fix", 1, false, two[]);
    assert(two == [0, 2, 1]);
    // A base and its mark as two glyphs of one cluster: one grapheme.
    letterSpacingGaps([G(0), G(0), G(3)], "e\u0301x", 1, false, gaps[]);
    assert(gaps == [0, 0, 1, 1]);
    // ... and as two clusters, as shaping by monotone characters gives a
    // mark it could not compose: still one grapheme, either way.
    letterSpacingGaps([G(0), G(1), G(3)], "q\u0301x", 1, false, gaps[]);
    assert(gaps == [0, 0, 1, 1]);
    letterSpacingGaps([G(4), G(2), G(0)], "\u0628\u064E\u0633", 1, true, gaps[]);
    assert(gaps == [1, 1, 0, 0]);
}

// A face's identity by content: two binds of the same bytes keep one atlas
// serial, and different bytes at a recycled address do not. Hashed (BLAKE3,
// its first eight bytes): the length, the first and the last 64 KiB, and 4
// KiB at each sixteenth between — or, `whole`, every byte. Hashing whole
// faces (FNV-1a, byte by byte) took 170 ms over a desktop's fallback faces,
// and faulted every page of every mapped fallback in, before the first
// frame: a CJK collection alone is 32 MiB. A sampled identity is a
// candidate only: two same-length faces may differ where it does not look
// (`CellFace.sameBytes` compares them), and a face whose earlier bytes may
// be gone when it is matched (a flow face) is hashed whole.
private ulong contentHashOf(scope const(ubyte)[] bytes, bool whole = false) @safe pure nothrow @nogc
{
    import sparkles.base.hash.blake3 : Blake3;

    enum edge = 64 * 1024, sample = 4 * 1024, samples = 16;
    Blake3 hasher;
    ubyte[8] length;
    foreach (i; 0 .. 8)
        length[i] = cast(ubyte) (ulong(bytes.length) >> (8 * i));
    hasher.put(length[]);
    if (whole || bytes.length <= 2 * edge + samples * sample)
        hasher.put(bytes);
    else
    {
        hasher.put(bytes[0 .. edge]);
        const middle = bytes.length - 2 * edge;
        foreach (k; 1 .. samples)
        {
            const at = edge + middle / samples * k - sample / 2;
            hasher.put(bytes[at .. at + sample]);
        }
        hasher.put(bytes[$ - edge .. $]);
    }
    const digest = hasher.finish();
    ulong h;
    foreach (i; 0 .. 8)
        h |= ulong(digest[i]) << (8 * i);
    return h;
}

@("ui_vulkan.canvas.contentHashOfDistinguishesBytes")
@safe pure nothrow @nogc unittest
{
    assert(contentHashOf(cast(const(ubyte)[]) "face") == contentHashOf(cast(const(ubyte)[]) "face"));
    assert(contentHashOf(cast(const(ubyte)[]) "face") != contentHashOf(cast(const(ubyte)[]) "facc"));
    assert(contentHashOf(cast(const(ubyte)[]) "face") != contentHashOf(cast(const(ubyte)[]) "faces"));
    assert(contentHashOf(null) != 0, "the empty face is nobody's hash by accident");
}

@("ui_vulkan.canvas.contentHashOfSamplesLargeFaces")
@safe pure nothrow unittest
{
    // Past the sampled size: the head, the tail and the length all count.
    auto a = new ubyte[](1 << 20);
    auto b = a.dup;
    assert(contentHashOf(a) == contentHashOf(b));
    b[10] = 1;
    assert(contentHashOf(a) != contentHashOf(b), "the table directory's bytes");
    b[10] = 0;
    b[$ - 1] = 1;
    assert(contentHashOf(a) != contentHashOf(b), "the last bytes");
    assert(contentHashOf(a) != contentHashOf(a[0 .. $ - 1]), "the length");
    // Between the samples only the whole hash looks.
    b[$ - 1] = 0;
    b[64 * 1024 + 100] = 1;
    assert(contentHashOf(a) == contentHashOf(b), "sampled: unseen");
    assert(contentHashOf(a, whole: true) != contentHashOf(b, whole: true), "whole: seen");
    assert(contentHashOf(a, whole: true) == contentHashOf(a.dup, whole: true));
}

// `ppem` scaled by `a / b`, exactly.
private auto scaledPpem(Ppem ppem, ulong a, ulong b) @safe pure nothrow @nogc
{
    import sparkles.base.text.layout_units : I128, Rational, U128;

    return Ppem.fromRational(Rational(I128(U128(ppem.numerator * a, 0)), U128(ppem.denominator * b, 0)));
}

static if (canShape)
{
    // One face's shaper, through `sparkles.font.cluster_shaping`, whose narrow
    // interface keeps the engine's modules out of this build (see there).
    private struct ShaperSlot
    {
        import sparkles.font : Instance;
        import sparkles.font.cluster_shaping : closeClusterShaper, ClusterShaper, openClusterShaper,
            reinstanceClusterShaper;

        uint serial;
        ClusterShaper* handle;
        bool tried; // made, or found the engine unable to shape this face
        Instance instance;

        void make(uint s, in Instance inst) @system
        {
            handle = openClusterShaper(&inst);
            serial = s;
            tried = true;
            instance = inst;
        }

        void update(in Instance inst) @system
        {
            if (instance.size == inst.size && instance.coords == inst.coords) return;
            if (!reinstanceClusterShaper(handle, &inst))
            {
                const previous = serial;
                release();
                make(previous, inst);
            }
            else instance = inst;
        }

        void release() @system
        {
            closeClusterShaper(handle);
            handle = null;
            tried = false;
        }
    }
}

version (unittest) static if (canShape)
{
    // An uncreated canvas wired to measure through its painter, as `create`
    // wires it: shaping and measuring need no device.
    private void wireForMeasuring(B)(ref VulkanCanvas!B c) @system
    {
        c.painter_.images = CanvasImages(&c.resolveImage, &c.resolveGlyph, &c.textMetrics_,
            &c.resolveCluster, &c.interfaceStep, &c.interfaceMaps,
            &c.resolveGlyphId);
    }

    private const(ubyte)[] testFont(string name) @system
    {
        import std.file : read;
        import std.path : buildPath;
        import std.process : environment;

        const root = environment.get("SPARKLES_FONTS_PATH");
        assert(root.length, "SPARKLES_FONTS_PATH is unset: run inside `nix develop`");
        return cast(const(ubyte)[]) read(buildPath(root, name));
    }
}

/// A flow face is one handle per (content, member, coordinates): bound again
/// it is the same handle, at another address too; each weight of a variable
/// file is its own atlas face; at least 32 bind, and past the table nothing.
@("ui_vulkan.canvas.flowFaceHandles")
@system unittest
{
    static if (canShape)
    {
        import std.format : format;
        import std.math : abs;
        const sans = testFont("NotoSans.ttf");
        VulkanCanvas!DeviceMemoryBackend canvas;
        scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
        UserCoordinate[1] wght(int w) => [UserCoordinate(Tag("wght"), w << 16)];

        const light = canvas.flowFace(sans, 0, wght(300), 0);
        const medium = canvas.flowFace(sans, 0, wght(500), 0);
        const heavy = canvas.flowFace(sans, 0, wght(800), 0);
        assert(light == 0 && medium == 1 && heavy == 2);
        assert(canvas.flowFace(sans, 0, wght(500), 0) == medium, "bound again: the same handle");
        assert(canvas.flowFace(sans, 0, null, 0) == 3, "the default instance is another");
        const serials = [canvas.flowSerial(light), canvas.flowSerial(medium), canvas.flowSerial(heavy)];
        assert(serials[0] && serials[0] != serials[1] && serials[1] != serials[2] && serials[0] != serials[2],
            "each weight its own atlas face");

        // The same content at another address: the same handle, its bytes moved.
        const copy = sans.dup;
        assert(canvas.flowFace(copy, 0, wght(800), 0) == heavy);
        assert(canvas.flowFaces_[][heavy].face.bytes.ptr == copy.ptr);
        assert(canvas.flowSerial(heavy) == serials[2]);

        // Not a face; an unbound handle; a size of nothing.
        static immutable ubyte[16] junk;
        assert(canvas.flowFace(junk[], 0, null, 0) < 0);
        assert(canvas.flowFace(null, 0, null, 0) < 0);
        assert(canvas.flowSizeStep(99, 16 * 64) < 0 && canvas.flowSizeStep(-1, 16 * 64) < 0);
        assert(canvas.flowSizeStep(light, 0) < 0);

        // Steps: one per (face, size), asked again the same.
        const a = canvas.flowSizeStep(light, 18 * 64 + 32);
        const b = canvas.flowSizeStep(heavy, 18 * 64 + 32);
        const c = canvas.flowSizeStep(light, 37 * 64);
        assert(a >= 0 && b >= 0 && c >= 0 && a != b && a != c && b != c);
        assert(canvas.flowSizeStep(light, 18 * 64 + 32) == a);
        assert(canvas.isFlowStep(a) && !canvas.isFlowStep(0));
        const m = canvas.flowSizeMetrics(a);
        assert(m[0] > 0 && m[1] > 0 && abs(m[0] / 64.0 - canvas.interfaceStep(a).ascent) < 1);

        // More (face, size) pairs than slots: every step still names its own.
        foreach (i; 0 .. 100)
        {
            const st = canvas.flowSizeStep(i % 2 ? light : heavy, 10 * 64 + i * 16);
            assert(st >= 0 && canvas.flowSizeMetrics(st)[0] == (10 * 64 + i * 16) * 1069 / 1000);
        }

        // At least 32 faces; past the table, none.
        int bound = 4;
        foreach (w; 0 .. 100)
        {
            const h = canvas.flowFace(sans, 0, wght(101 + w), 0);
            if (h < 0)
                break;
            assert(h == bound++);
        }
        assert(bound == 64 && bound >= 32);
        assert(canvas.flowFace(sans, 0, wght(300), 0) == light, "a bound face is still found");
    }
}

/// A face keeps its atlas serial at other storage only for the same bytes:
/// a same-length face that differs where the sampled hash does not look is
/// another atlas face, for the cell font, a fallback, the interface font,
/// the specimen and a flow face alike, so no glyph of the old one is drawn
/// for it.
@("ui_vulkan.canvas.aSerialFollowsTheBytes")
@system unittest
{
    static if (canShape)
    {
        import sparkles.ui.style : TypeStep;

        const sans = testFont("NotoSans.ttf");
        // A glyph byte past the first 64 KiB and before the first sample.
        auto edited = sans.dup;
        edited[64 * 1024 + 100] ^= 1;
        assert(contentHashOf(edited) == contentHashOf(sans), "the sampled hash misses the edit");
        const copy = sans.dup;
        // On the heap: the interface font's binding is large for a test's stack.
        auto canvas = new VulkanCanvas!DeviceMemoryBackend;
        scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
        const metrics = TextMetrics(ascent: 18);
        const ppem = Ppem.fromInteger(24).value;

        const(ubyte)[][FaceStyle.max + 1] faces;
        uint[2] cellSerials(const(ubyte)[] bytes)
        {
            faces[FaceStyle.regular] = bytes;
            assert(canvas.cellFont(faces, ppem, metrics, [FallbackFace(bytes, ppem)]));
            return [canvas.faces_[FaceStyle.regular].serial, canvas.fallbacks_[0].serial];
        }
        const cell = cellSerials(sans);
        assert(cellSerials(copy) == cell, "the same bytes elsewhere: the same faces");
        const changed = cellSerials(edited);
        assert(changed[0] != cell[0] && changed[1] != cell[1], "other bytes: other faces");

        int[TypeStep.max + 1] steps = 16;
        uint interfaceSerial(const(ubyte)[] bytes)
        {
            assert(canvas.interfaceFont(bytes, null, steps));
            return canvas.interfaceFaces_[0][0].serial;
        }
        const ui = interfaceSerial(sans);
        assert(interfaceSerial(copy) == ui && interfaceSerial(edited) != ui);

        uint specimenSerial(const(ubyte)[] bytes)
        {
            assert(canvas.specimenFont(bytes, 0, ppem, null, metrics));
            return canvas.specimenFaces_[0].serial;
        }
        const specimen = specimenSerial(sans);
        assert(specimenSerial(copy) == specimen && specimenSerial(edited) != specimen);

        const flow = canvas.flowFace(sans, 0, null, 0);
        assert(canvas.flowFace(copy, 0, null, 0) == flow, "the same bytes elsewhere: the same handle");
        const other = canvas.flowFace(edited, 0, null, 0);
        assert(other >= 0 && other != flow && canvas.flowSerial(other) != canvas.flowSerial(flow));

        // A caller's identity, as the text demos pass text-layout's: a
        // sample of the bytes, the same for both files. It keys only its own
        // storage, so the edited file gets its own handle and atlas serial,
        // and the first keeps its bytes.
        auto first = sans.dup, second = edited.dup;
        const sampled = contentHashOf(first);
        assert(contentHashOf(second) == sampled);
        const a = canvas.flowFace(first, 0, null, sampled);
        const b = canvas.flowFace(second, 0, null, sampled);
        assert(a >= 0 && b >= 0 && a != b, "one identity, two contents: two handles");
        assert(canvas.flowSerial(a) != canvas.flowSerial(b));
        assert(canvas.flowFaces_[][a].face.bytes is first && canvas.flowFaces_[][b].face.bytes is second);
        assert(canvas.flowFace(first, 0, null, sampled) == a, "its own storage again: its handle");
        // Bound again without one, the storage keeps the identity it came with.
        assert(canvas.flowFace(second, 0, null, 0) == b);
    }
}

/// What a flow step measures is what its face's shaper reports: the
/// advances summed, at the step's exact em, for each weight its own; a run
/// longer than one shaping call is its words' widths; right to left too.
@("ui_vulkan.canvas.flowWidthIsTheShapersAdvance")
@system unittest
{
    static if (canShape)
    {
        import std.format : format;
        import std.math : abs;
        import sparkles.font.cluster_shaping : ClusterGlyph, shapeCluster;

        const mono = testFont("DejaVuSansMono.ttf");
        const sans = testFont("NotoSans.ttf");
        const arabic = testFont("NotoSansArabic.ttf");
        const emoji = testFont("NotoColorEmoji.ttf");
        VulkanCanvas!DeviceMemoryBackend canvas;
        scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
        wireForMeasuring(canvas);
        UserCoordinate[1] wght(int w) => [UserCoordinate(Tag("wght"), w << 16)];
        const light = canvas.flowFace(sans, 0, wght(300), 0);
        const heavy = canvas.flowFace(sans, 0, wght(800), 0);
        const step = canvas.flowSizeStep(light, 18 * 64 + 32);
        assert(canvas.flowWidthPx(step, "Hello") < 0, "no cell font: nothing measures");
        assert(canvas.cellFont(mono, 18, TextMetrics(ascent: 16)));

        enum text = "Wavy AVATAR line";
        double shaped(int st, string s, ClusterDirection dir = ClusterDirection.automatic)
        {
            auto face = &canvas.flowStepFaces_[][st - canvas.firstFlowStep];
            ClusterGlyph[64] glyphs;
            const n = shapeCluster(canvas.shaperFor(face), s, face.ppem.numerator, face.ppem.denominator,
                glyphs[], dir);
            assert(n > 0);
            double sum = 0;
            foreach (g; glyphs[0 .. n])
                sum += g.advance;
            return sum;
        }
        const w = canvas.flowWidthPx(step, text);
        assert(w > 0 && w == shaped(step, text), format("%s vs %s", w, shaped(step, text)));
        const bold = canvas.flowSizeStep(heavy, 18 * 64 + 32);
        assert(canvas.flowWidthPx(bold, text) > w + 4, "the heavier weight is wider");
        const twice = canvas.flowSizeStep(light, 37 * 64);
        assert(abs(canvas.flowWidthPx(twice, text) - 2 * w) < 1);
        assert(canvas.flowWidthPx(0, text) < 0, "an interface step is not a flow step");

        // A run past one shaping call: its words, each shaped whole.
        enum word = "lorem ";
        string many;
        double words = 0;
        foreach (_; 0 .. 30)
        {
            many ~= word;
            words += canvas.flowWidthPx(step, word);
        }
        assert(many.length > 64 * 2);
        assert(abs(canvas.flowWidthPx(step, many) - words) < 0.01,
            format("%s vs %s", canvas.flowWidthPx(step, many), words));

        // Arabic, shaped right to left (resolved from its first strong letter).
        const ar = canvas.flowFace(arabic, 0, null, 0);
        const arStep = canvas.flowSizeStep(ar, 24 * 64);
        enum salam = "السلام عليكم";
        const rtl = canvas.flowWidthPx(arStep, salam, ClusterDirection.rtl);
        assert(rtl > 0 && rtl == shaped(arStep, salam, ClusterDirection.rtl));
        assert(canvas.flowWidthPx(arStep, salam) == rtl);

        // Letter-spaced Arabic stays joined: the run is shaped whole and the
        // spacing laid between its glyphs, so its width is the joined run's
        // plus the spacing per grapheme — not its letters shaped apart.
        {
            import std.algorithm.searching : all;
            import sparkles.base.text.grapheme : byGraphemeCluster;

            enum salaam = "سلام";
            auto face = &canvas.flowStepFaces_[][arStep - canvas.firstFlowStep];
            ClusterGlyph[16] joined, alone;
            const n = shapeCluster(canvas.shaperFor(face), salaam, face.ppem.numerator,
                face.ppem.denominator, joined[], ClusterDirection.rtl);
            double apart = 0;
            size_t graphemes;
            bool formsDiffer;
            foreach (c; byGraphemeCluster(salaam))
            {
                const m = shapeCluster(canvas.shaperFor(face), c.slice, face.ppem.numerator,
                    face.ppem.denominator, alone[], ClusterDirection.rtl);
                assert(m == 1);
                apart += alone[0].advance;
                // The letter's glyph in the joined run (visual order: reversed).
                formsDiffer |= joined[n - 1 - graphemes].glyph != alone[0].glyph;
                ++graphemes;
            }
            assert(n == 4 && graphemes == 4);
            assert(formsDiffer, "joined, the letters take their connecting forms");
            const plain = shaped(arStep, salaam, ClusterDirection.rtl);
            assert(abs(plain - apart) > 0.5, "isolated forms advance otherwise: the check discriminates");
            enum spacing = 3.0;
            const spaced = canvas.flowWidthPx(arStep, salaam, ClusterDirection.rtl, spacing);
            assert(abs(spaced - (plain + graphemes * spacing)) < 1e-9,
                format("%s vs %s + %s", spaced, plain, graphemes * spacing));
            // Where the spacing goes: before each glyph in visual order, the
            // last letter's at the run's left edge.
            double[17] gaps;
            letterSpacingGaps(joined[0 .. n], salaam, spacing, true, gaps[0 .. n + 1]);
            assert(gaps[0 .. n + 1] == [spacing, spacing, spacing, spacing, 0]);

            // A mark the face has no precomposed form for shapes to a glyph
            // of its own, in a cluster of its own (monotone characters): the
            // spacing still follows the grapheme, never parts the mark from
            // its base. Left to right, after the mark; right to left, before
            // the mark, which precedes its base in visual order.
            enum vowelled = "\u0628\u064E\u0633"; // beh, fatha, seen
            const v = shapeCluster(canvas.shaperFor(face), vowelled, face.ppem.numerator,
                face.ppem.denominator, joined[], ClusterDirection.rtl);
            // Seen, then the fatha, then beh (its dot a glyph of its own).
            assert(v >= 3 && joined[0].cluster == 4 && joined[1].cluster == 2,
                format("%s", joined[0 .. v]));
            letterSpacingGaps(joined[0 .. v], vowelled, spacing, true, gaps[0 .. v + 1]);
            assert(gaps[0] == spacing && gaps[1] == spacing && gaps[2 .. v + 1].all!(g => g == 0),
                format("%s", gaps[0 .. v + 1]));

            auto latin = &canvas.flowStepFaces_[][step - canvas.firstFlowStep];
            enum marked = "q\u0301x"; // no precomposed q-acute exists
            const q = shapeCluster(canvas.shaperFor(latin), marked, latin.ppem.numerator,
                latin.ppem.denominator, joined[], ClusterDirection.ltr);
            assert(q == 3 && joined[0].cluster == 0 && joined[1].cluster == 1 && joined[2].cluster == 3,
                format("%s", joined[0 .. q]));
            letterSpacingGaps(joined[0 .. q], marked, spacing, false, gaps[0 .. q + 1]);
            assert(gaps[0 .. q + 1] == [0, 0, spacing, spacing], format("%s", gaps[0 .. q + 1]));
        }

        // A colour face binds and measures like any other.
        const em = canvas.flowFace(emoji, 0, null, 0);
        assert(em >= 0 && canvas.flowFaces_[][em].face.colour);
        assert(canvas.flowMaps(em, '\U0001F600') && !canvas.flowMaps(em, 'q'));
        const emStep = canvas.flowSizeStep(em, 20 * 64);
        assert(canvas.flowWidthPx(emStep, "\U0001F600\U0001F680") > 30);

        // A face with no space glyph gives the shaper nothing to show a
        // hidden scalar as, so it deletes it: a run of nothing else shapes
        // to no glyphs. That is a shape, zero wide, spaced per grapheme —
        // not a glyph the face lacks.
        const supplement = canvas.flowFace(testFont("NotoSansTamilSupplement-Regular.otf"), 0, null, 0);
        const supplementStep = canvas.flowSizeStep(supplement, 20 * 64);
        static struct Hidden { string text; size_t graphemes; }
        foreach (hidden; [Hidden("\u2060", 1), Hidden("\u202A\u202C", 2)])
        {
            const plain = canvas.flowWidthPx(supplementStep, hidden.text);
            assert(plain == 0, format("%s", plain));
            const spaced = canvas.flowWidthPx(supplementStep, hidden.text, ClusterDirection.automatic, 3);
            assert(spaced == 3 * hidden.graphemes, format("%s", spaced));
        }
    }
}

/// A tall face at a large size: its ascent, in 1/64 px, passes `int`'s
/// range before the division by the em brings it back, so the step's
/// ascent is computed wide, as its span and `flowSizeMetrics` are.
@("ui_vulkan.canvas.aLargeStepsAscentDoesNotWrap")
@system unittest
{
    static if (canShape)
    {
        import std.format : format;

        auto bytes = testFont("NotoSans.ttf").dup;
        // The `hhea` table's ascender (offset 4), raised to 32000 units.
        const tables = bytes[4] << 8 | bytes[5];
        bool raised;
        foreach (t; 0 .. tables)
        {
            const record = bytes[12 + 16 * t .. 12 + 16 * (t + 1)];
            if (record[0 .. 4] != cast(const(ubyte)[]) "hhea")
                continue;
            const at = record[8] << 24 | record[9] << 16 | record[10] << 8 | record[11];
            bytes[at + 4 .. at + 6] = [32_000 >> 8, 32_000 & 0xFF];
            raised = true;
        }
        assert(raised);
        VulkanCanvas!DeviceMemoryBackend canvas;
        scope (exit) foreach (ref slot; canvas.shapers_) slot.release();
        wireForMeasuring(canvas);
        const face = canvas.flowFace(bytes, 0, null, 0);
        assert(face >= 0);
        enum size64 = 70_000; // 32000 × 70000 > int.max
        const step = canvas.flowSizeStep(face, size64);
        assert(step >= 0);
        const metrics = canvas.flowSizeMetrics(step);
        const ascent = canvas.interfaceStep(step).ascent;
        assert(ascent > 0 && ascent == (metrics[0] + 32) / 64, format("%s vs %s", ascent, metrics[0]));
    }
}
