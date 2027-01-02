/**
What a command buffer recorded, as data.

A backend keeps these beside its native recording when the device asks for
them: the seam where the debug mode's replay (RHV3) and the capture of
submissions (RHQ9) read what each command touches, without decoding anything
native. A command names here what it was given; its effective scopes are
computed by `sparkles.rhi.stages`, the same way everywhere.
*/
module sparkles.rhi.record;

import sparkles.rhi.stages : Access, Stage;
import sparkles.rhi.types;

/// Which command a record holds. Later commands add members, never shapes.
enum CommandKind : ubyte
{
    barrier,
    copyMemory,
    initializeTexture,
    copyMemoryToTexture,
    copyTextureToMemory,
    copyTexture,
    blitTexture,
    setTextureDescriptorHeap,
    setSamplerDescriptorHeap,
    beginRenderPass,
    endRenderPass,
    bindPso,
    setViewport,
    setScissor,
    setDepthStencil,
    setBlendConstants,
    draw,
    drawIndexed,
    drawIndirect,
    drawIndexedIndirect,
    drawMesh,
    dispatch,
    dispatchIndirect,
    writeTimestamp,
}

/// A render pass, as it was begun.
struct RenderPassRecord
{
    ColorAttachment[8] colors; /// `colorCount` of them.
    uint colorCount; /// ditto
    DepthStencilAttachment depthStencil;
    Uint32x2 offset; /// The render area, never empty.
    Uint32x2 extent; /// ditto
    bool resumes;
    bool suspends;
}

/// One recorded command.
struct CommandRecord
{
    CommandKind kind;
    Stage before; /// A barrier's sides, as named; the first is a timestamp's stage.
    Stage after; /// ditto
    Access beforeAccess; /// ditto
    Access afterAccess; /// ditto
    GpuRange source; /// The bytes a copy reads.
    GpuRange destination; /// The bytes it writes.
    Texture* sourceTexture; /// The texture it reads.
    Texture* destinationTexture; /// The texture it writes, or initializes.
    TextureRegion sourceRegion; /// Of those.
    TextureRegion destinationRegion; /// ditto
    MemoryLayout layout; /// Of the memory a texture is copied with.
    Filter filter; /// A blit's.
    TextureDescriptorHeap* textures; /// The heap set.
    SamplerDescriptorHeap* samplers; /// ditto
    RenderPassRecord pass;
    Pso* pso; /// The PSO bound.
    Viewport viewport;
    Scissor scissor;
    DepthStencilState* depthStencil;
    float[4] blendConstants = 0;
    ulong root; /// A draw's or a dispatch's.
    GpuRange indices; /// A draw's.
    IndexType indexType; /// ditto
    IndirectRange arguments; /// Where a draw's or a dispatch's lie.
    DrawDesc draw;
    DrawIndexedDesc drawIndexed;
    Uint32x3 groups; /// A mesh draw's or a dispatch's.
    uint slot; /// A timestamp's.
    /// One more than the index of the buffer's next record in its pool; zero
    /// ends the list.
    package(sparkles.rhi) uint next;
}

/// The records of one command buffer, in the order they were recorded.
struct CommandRecords
{
    package(sparkles.rhi) const(CommandRecord)[] pool;
    package(sparkles.rhi) uint at;

@safe pure nothrow @nogc:
    /// The input range primitives.
    bool empty() const => at == 0;
    ref const(CommandRecord) front() const return => pool[at - 1]; /// ditto
    void popFront() { at = pool[at - 1].next; } /// ditto
}
