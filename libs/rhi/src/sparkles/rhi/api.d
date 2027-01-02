/**
The functions of the API ($(LINK2 ../../../../docs/specs/rhi/SPEC.md,
specification)).

Each is documented here and lives in a backend: a build has one, and today that
is Vulkan with descriptor heaps. Handles name objects of one device, and a
handle of another device or a dangling one is a programmer error that nothing
here detects, unless a function says it does.

Every function is `nothrow`, and all but `createDevice` are `@nogc`. They are
`@system`: a handle is a pointer the program may have destroyed.
*/
module sparkles.rhi.api;

import core.time : Duration;

import std.typecons : Nullable;

import sparkles.rhi.stages : Access, Stage;
import sparkles.rhi.types;

static import sparkles.rhi.vulkan.commands;
static import sparkles.rhi.vulkan.descriptors;
static import sparkles.rhi.vulkan.device;
static import sparkles.rhi.vulkan.memory;
static import sparkles.rhi.vulkan.passes;
static import sparkles.rhi.vulkan.pipelines;
static import sparkles.rhi.vulkan.queue;
static import sparkles.rhi.vulkan.textures;
static import sparkles.rhi.vulkan.timestamps;
import sparkles.rhi.vulkan.state : st;

private alias commands_ = sparkles.rhi.vulkan.commands;
private alias descriptors = sparkles.rhi.vulkan.descriptors;
private alias device_ = sparkles.rhi.vulkan.device;
private alias memory = sparkles.rhi.vulkan.memory;
private alias passes = sparkles.rhi.vulkan.passes;
private alias pipelines = sparkles.rhi.vulkan.pipelines;
private alias queue_ = sparkles.rhi.vulkan.queue;
private alias textures = sparkles.rhi.vulkan.textures;
private alias timestamps = sparkles.rhi.vulkan.timestamps;

@system nothrow:
pragma(inline, true):

// ---------------------------------------------------------------------------
// The device

/**
Opens the best GPU that meets the backend's requirements. Without one the error
is `unsupported`, and the diagnostic callback is told each extension and
feature the best candidate lacks (RHG6).
*/
DeviceInit createDevice(in DeviceDesc desc = DeviceDesc.init) => device_.createDevice(desc);

@nogc:

/**
Closes a device that nothing else uses. Everything made from it is destroyed
first. A live device's submissions have all been observed complete; a lost one
whose drain is not established is quarantined, and its native objects stay
until the process ends (RHG4, RHQ8).
*/
void destroyDevice(Device* device) => device_.destroyDevice(device);

/// The capability record, with the device's status as it is now (RHG5).
DeviceCaps deviceCaps(Device* device) => device_.deviceCaps(device);

/// A number no other device of this process has (RHQ7).
ulong deviceGeneration(Device* device) => st(device).generation;

/// Whether the device is lost, and what became of its drain.
DeviceStatus deviceStatus(Device* device) => queue_.statusOf(*st(device));

/// Replaces the diagnostic callback. One thread at a time, with no call on the
/// device in progress elsewhere (RHG2, RHG3).
void setDiagnostics(Device* device, Diagnostics diagnostics)
{
    st(device).diagnostics = diagnostics;
}

/**
Waits until the device runs nothing. The caller stops every other use of the
device first. `deviceLost` is returned only once the driver runs no more work
for the program, so it establishes the drain: memory the device used may be
freed, and the library frees its own. `outOfMemory` and `driverError` establish
nothing, and the call may be made again (RHQ6).
*/
GpuError waitIdle(Device* device) => queue_.waitIdle(device);

/**
Gives up the drain of a lost device: no native object of it is released for the
rest of the process (RHQ15). Returns whether the device is quarantined now; a
live or a drained device is left as it is.
*/
bool quarantineDevice(Device* device) => queue_.quarantineDevice(device);

// ---------------------------------------------------------------------------
// Queues and timelines

/**
Hands `desc`'s command buffers to the queue of the flat index `queue` (RHQ2).

$(UL
$(LI `none`: accepted. What it uses stays in use until its completion point is
    observed.)
$(LI `outOfMemory`, `invalidArgument`, or a poisoned buffer's error: rejected.
    Nothing ran, the buffers are as they were, and the value may be used again.)
$(LI `deviceLost`: uncertain. Treat the work as pending until the drain.)
)

Everything `desc` names stays alive until the call returns, whatever another
thread has observed meanwhile (RHQ16).
*/
GpuError submit(Device* device, in SubmitDesc desc, uint queue = 0) => queue_.submit(device, desc, queue);

/// Sizes what `submit` may use on a queue that is not in use: `outOfMemory`
/// leaves the old reservation.
GpuError reserveQueue(Device* device, uint queue, QueueReservation size) => queue_.reserveQueue(device, queue, size);

/// A timeline that submissions to the queue of index `queue` signal, starting
/// at `initial`; null on failure (RHQ3).
Timeline* createTimeline(Device* device, uint queue = 0, ulong initial = 0)
    => queue_.createTimeline(device, queue, initial);

/// Destroys a timeline that no submission, wait or release still uses. On a
/// lost device it waits for calls in progress, never for the GPU.
void destroyTimeline(Timeline* timeline) => queue_.destroyTimeline(timeline);

/**
Waits at most `timeout` for a point. Zero polls and `Duration.max` waits without
limit. `none` is an observation of the point: everything it covers is complete.
Once a loss has been observed the result is `deviceLost`, for a point reached
earlier too (RHQ4, RHQ5).
*/
GpuError waitTimeline(TimelinePoint point, Duration timeout = Duration.max) => queue_.waitTimeline(point, timeout);

/// A timeline's value now: an observation of every point up to it.
GpuError queryTimeline(Timeline* timeline, out ulong value) => queue_.queryTimeline(timeline, value);

// ---------------------------------------------------------------------------
// Memory

/// `size` bytes of GPU memory, or an empty heap that says why (RHM1).
GpuHeap createGpuHeap(Device* device, ulong size, MemoryType type = MemoryType.cpuVisible)
    => memory.createGpuHeap(device, size, type);

/// Releases a heap that nothing uses; an empty one is ignored (RHM3).
void destroyGpuHeap(in GpuHeap heap) => memory.destroyGpuHeap(heap);

/// `size` bytes that textures are placed in, or an empty heap (RHM6).
TextureHeap createTextureHeap(Device* device, ulong size) => memory.createTextureHeap(device, size);

/// Releases a texture heap with no texture in it.
void destroyTextureHeap(in TextureHeap heap) => memory.destroyTextureHeap(heap);

/// What a texture of `desc` occupies, or zero where it is refused (RHM7).
SizeAlign getTextureSizeAlign(Device* device, in TextureDesc desc) => memory.getTextureSizeAlign(device, desc);

/// Places a texture at `offset` in `heap`. Null for a description
/// `getTextureSizeAlign` refuses, or an offset that is not aligned for it or
/// leaves too little room.
Texture* createTexture(Device* device, in TextureDesc desc, in TextureHeap heap, ulong offset)
    => memory.createTexture(device, desc, heap, offset);

/// Destroys a texture whose views are destroyed.
void destroyTexture(Texture* texture) => memory.destroyTexture(texture);

/// One slice of one level of `texture`, to attach.
RenderView* createRenderView(Texture* texture, in RenderViewDesc desc = RenderViewDesc.init)
    => textures.createRenderView(texture, desc);

/// Destroys a view that no recording or submission still uses.
void destroyRenderView(RenderView* view) => textures.destroyRenderView(view);

// ---------------------------------------------------------------------------
// Descriptors

/// A heap of `capacity` slots for texture descriptors, undefined until written;
/// null on failure (RHD1).
TextureDescriptorHeap* createTextureDescriptorHeap(Device* device, uint capacity)
    => descriptors.createHeap!TextureDescriptorHeap(device, capacity);

/// ditto
void destroyTextureDescriptorHeap(TextureDescriptorHeap* heap) => descriptors.destroyHeap(heap);

/// ditto: for samplers
SamplerDescriptorHeap* createSamplerDescriptorHeap(Device* device, uint capacity)
    => descriptors.createHeap!SamplerDescriptorHeap(device, capacity);

/// ditto
void destroySamplerDescriptorHeap(SamplerDescriptorHeap* heap) => descriptors.destroyHeap(heap);

/**
Makes `slot` name a part of `texture`, sampled or storage as `desc` says, at
once. The program sees to it that no accepted work may read the slot (RHD4);
threads may write and copy to slots of their own at the same time (RHD5). After
a failure the slot holds what it held (RHD3): `unsupported` is a format this
device cannot read or write so, and `invalidArgument` what no device can do
(RHG1).
*/
GpuError writeTextureDescriptor(TextureDescriptorHeap* heap, uint slot, Texture* texture,
    in TextureDescriptorDesc desc = TextureDescriptorDesc.init)
    => descriptors.writeTextureDescriptor(heap, slot, texture, desc);

/// ditto: of a sampler. An anisotropic one is `unsupported` without the capability.
GpuError writeSampler(SamplerDescriptorHeap* heap, uint slot, in SamplerDesc desc = SamplerDesc.init)
    => descriptors.writeSampler(heap, slot, desc);

/// Copies `count` slots, kinds and all, as if every one were read before any is
/// written: the two ranges may overlap (RHD2). Both heaps are of one device; to
/// pair those of two is a programmer error that is not noticed.
GpuError copyTextureDescriptors(TextureDescriptorHeap* destination, uint destinationSlot,
    TextureDescriptorHeap* source, uint sourceSlot, uint count = 1)
    => descriptors.copySlots!"copyTextureDescriptors"(destination, destinationSlot, source, sourceSlot, count);

/// ditto
GpuError copySamplers(SamplerDescriptorHeap* destination, uint destinationSlot,
    SamplerDescriptorHeap* source, uint sourceSlot, uint count = 1)
    => descriptors.copySlots!"copySamplers"(destination, destinationSlot, source, sourceSlot, count);

// ---------------------------------------------------------------------------
// Pipelines

/**
A raster PSO; null when it is refused. The binaries are SPIR-V for descriptor
heaps, whose root is the block at set 0 and binding 0 (RHP2), and are not read
after the call. Refused are a binary that is no whole module, one without the
entry point, one that declares a capability of descriptor arrays, which the path
leaves off, a workgroup size that is not the module's, that the module leaves to
a specialization constant or that the device does not run (RHP1, RHP4,
`ShaderStage.workgroupSize`), a format that lacks the use (RHG9),
and mesh shaders and a depth-bias clamp where the capability record has none. A
module built for emulated descriptor heaps that declares no such capability is not
told apart, and goes to the driver.
*/
Pso* createRasterPso(Device* device, in RasterPsoDesc desc) => pipelines.createRasterPso(device, desc);

/// A compute PSO; null when it is refused.
Pso* createComputePso(Device* device, in ComputePsoDesc desc) => pipelines.createComputePso(device, desc);

/// Destroys a PSO that no recording or submission still uses.
void destroyPso(Pso* pso) => pipelines.destroyPso(pso);

/// Depth and stencil state, made once and set while recording; null on failure
/// (RHP7).
DepthStencilState* createDepthStencilState(Device* device, in DepthStencilDesc desc)
    => pipelines.createDepthStencilState(device, desc);

/// ditto
void destroyDepthStencilState(DepthStencilState* state) => pipelines.destroyDepthStencilState(state);

// ---------------------------------------------------------------------------
// Recording

/// A pool for the command buffers one thread records for one queue, with the
/// storage `desc` names; null on failure (RHC1).
CommandPool* createCommandPool(Device* device, in CommandPoolDesc desc = CommandPoolDesc.init)
    => commands_.createCommandPool(device, desc);

/// Destroys a pool none of whose buffers is in use, and the buffers.
void destroyCommandPool(CommandPool* pool) => commands_.destroyCommandPool(pool);

/// Discards every buffer recorded from a pool, none of which is in use.
GpuError resetCommandPool(CommandPool* pool) => commands_.resetCommandPool(pool);

/// Adds to what a pool reserved: `outOfMemory` leaves it as it was.
GpuError reservePool(CommandPool* pool, uint commandBuffers, uint commands)
    => commands_.reservePool(pool, commandBuffers, commands);

/**
Starts a command buffer. It is never null: after a failure it is a poisoned one,
and past the pool's reservation an overflow buffer, which records nothing, may be
ended and named any number of times, and always fails with `outOfMemory`.
`endCommands` says which (RHC11).
*/
CommandBuffer* beginCommands(CommandPool* pool) => commands_.beginCommands(pool);

/// Ends a recording, returning its first failure: one with a render pass open fails
/// with `invalidArgument` (RHC10).
GpuError endCommands(CommandBuffer* commands) => commands_.endCommands(commands);

/**
Orders every earlier command of the queue in `before`, and every logically
earlier stage, before every later one in `after` and every logically later
stage, and makes the writes named by `beforeAccess` visible to the accesses
named by `afterAccess` (RHS1). Stages the queue or the device lacks are dropped
with their access kinds; a side left with none orders nothing.
*/
void barrier(CommandBuffer* commands, Stage before, Access beforeAccess, Stage after, Access afterAccess)
    => commands_.barrier(commands, before, beforeAccess, after, afterAccess);

/// Copies between two ranges of one size that do not overlap; of two sizes it
/// poisons the buffer with `invalidArgument`.
void copyMemory(CommandBuffer* commands, GpuRange destination, GpuRange source)
    => commands_.copyMemory(commands, destination, source);

/// Copies a texture's region from memory (RHC7). A region that is empty or leaves
/// its texture poisons the recording with `invalidArgument`, here and below.
void copyMemoryToTexture(CommandBuffer* commands, Texture* destination, in TextureRegion region, GpuRange source,
    MemoryLayout layout = MemoryLayout.init)
    => textures.copyMemoryToTexture(commands, destination, region, source, layout);

/// Copies a texture's region to memory.
void copyTextureToMemory(CommandBuffer* commands, GpuRange destination, Texture* source, in TextureRegion region,
    MemoryLayout layout = MemoryLayout.init)
    => textures.copyTextureToMemory(commands, destination, source, region, layout);

/// Copies one region to another of the same extent and format.
void copyTexture(CommandBuffer* commands, Texture* destination, in TextureRegion destinationRegion, Texture* source,
    in TextureRegion sourceRegion)
    => textures.copyTexture(commands, destination, destinationRegion, source, sourceRegion);

/// Scales one region into another (RHG11).
void blitTexture(CommandBuffer* commands, Texture* destination, in TextureRegion destinationRegion, Texture* source,
    in TextureRegion sourceRegion, Filter filter = Filter.linear)
    => textures.blitTexture(commands, destination, destinationRegion, source, sourceRegion, filter);

/// Prepares a texture for its first use, or its first after an alias; its
/// contents become undefined (RHM8).
void initializeTexture(CommandBuffer* commands, Texture* texture) => textures.initializeTexture(commands, texture);

/// Selects the heap whose slots shaders index, until another is set or the
/// buffer ends (RHD6).
void setTextureDescriptorHeap(CommandBuffer* commands, TextureDescriptorHeap* heap)
    => descriptors.setHeap(commands, heap);

/// ditto
void setSamplerDescriptorHeap(CommandBuffer* commands, SamplerDescriptorHeap* heap)
    => descriptors.setHeap(commands, heap);

/// Begins a render pass, or a segment of a suspended one (RHC3, RHC5). Poisons the
/// recording with `invalidArgument` when it has no attachment or more than eight
/// colours, when a view has not the aspect of its place, a depth or stencil view
/// among the colours or a colour view as depth and stencil, when two colours are
/// one subresource, when the area is empty or lies outside an attachment, and
/// inside a pass (RHC10).
void beginRenderPass(CommandBuffer* commands, in RenderPassDesc desc) => passes.beginRenderPass(commands, desc);

/// Ends it, in the recording that began it: a suspended segment as well. Outside a
/// pass it poisons the recording with `invalidArgument` (RHC10).
void endRenderPass(CommandBuffer* commands) => passes.endRenderPass(commands);

/// Binds a PSO, until the next render pass begins or ends (RHC4).
void bindPso(CommandBuffer* commands, Pso* pso) => passes.bindPso(commands, pso);

/// State of the render pass being recorded, which begins with RHG14's.
void setViewport(CommandBuffer* commands, Viewport viewport) => passes.setViewport(commands, viewport);

/// ditto
void setScissor(CommandBuffer* commands, Scissor scissor) => passes.setScissor(commands, scissor);

/// ditto
void setDepthStencil(CommandBuffer* commands, DepthStencilState* state) => passes.setDepthStencil(commands, state);

/// ditto
void setBlendConstants(CommandBuffer* commands, float[4] constants) => passes.setBlendConstants(commands, constants);

/// Draws; `root` is the address of the root data, or zero for a PSO that reads
/// none (RHP11).
void draw(CommandBuffer* commands, ulong root, in DrawDesc desc) => passes.draw(commands, root, desc);

/// ditto
void drawIndexed(CommandBuffer* commands, ulong root, GpuRange indices, IndexType type, in DrawIndexedDesc desc)
    => passes.drawIndexed(commands, root, indices, type, desc);

/// Draws whose arguments the GPU reads from memory (RHC6).
void drawIndirect(CommandBuffer* commands, ulong root, in IndirectRange arguments)
    => passes.drawIndirect(commands, root, arguments);

/// ditto
void drawIndexedIndirect(CommandBuffer* commands, ulong root, GpuRange indices, IndexType type,
    in IndirectRange arguments) => passes.drawIndexedIndirect(commands, root, indices, type, arguments);

/// Draws with a mesh PSO, `groups` of its first stage's workgroups. Poisons the
/// recording with `unsupported` where the capability record has no mesh shading.
void drawMesh(CommandBuffer* commands, ulong root, Uint32x3 groups) => passes.drawMesh(commands, root, groups);

/// Dispatches `groups` workgroups of the compute PSO.
void dispatch(CommandBuffer* commands, ulong root, Uint32x3 groups) => passes.dispatch(commands, root, groups);

/// ditto, with the counts read from memory
void dispatchIndirect(CommandBuffer* commands, ulong root, GpuRange arguments)
    => passes.dispatchIndirect(commands, root, arguments);

/// Writes a GPU time no earlier than `stage` of every earlier command, into
/// the buffer's timestamp slot `slot` (RHC8). Poisons the recording with
/// `unsupported` on a queue without timestamps, and with `invalidArgument` for a
/// slot that the pool has not or that this recording wrote before, and for what is
/// not one stage of the queue's, or `allCommands`.
void writeTimestamp(CommandBuffer* commands, uint slot, Stage stage)
    => timestamps.writeTimestamp(commands, slot, stage);

/// The time in a slot of a submission observed complete, in ticks; null where
/// the submission wrote none.
Nullable!ulong readTimestamp(CommandBuffer* commands, uint slot) => timestamps.readTimestamp(commands, slot);

// ---------------------------------------------------------------------------
// Retiring

/// A device's timelines, as the retire queue's clock.
struct DeviceClock
{
    Device* device; ///

@system nothrow @nogc:
    GpuError query(Timeline* timeline, out ulong value) => queryTimeline(timeline, value); ///
    GpuError wait(TimelinePoint point, Duration timeout) => waitTimeline(point, timeout); ///
    DeviceStatus status() => deviceStatus(device); ///
}
