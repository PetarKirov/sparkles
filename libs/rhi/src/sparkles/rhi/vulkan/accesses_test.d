/**
What a recorded command accesses, for the model of `sparkles.rhi.hazard_test`:
the copies and the render passes of
$(LINK2 ../../../../../docs/specs/rhi/commands.md, commands), section 2. What a
shader reaches the recording cannot say.
*/
module sparkles.rhi.vulkan.accesses_test;

version (unittest):

import sparkles.rhi;
import sparkles.rhi.hazard_test : Command, commandsOf, InPass, Part, touch;
import sparkles.rhi.record : CommandKind, CommandRecord, RenderPassRecord;
import sparkles.rhi.vulkan.state : st, Subresource;

package(sparkles.rhi):

/// The accesses of a command other than a draw, a dispatch or one of a pass.
/// `textures` gives a texture's bytes and number.
Command[] accessesOf(ref const CommandRecord r, scope Command delegate(const Texture*) textures)
{
    Command of(const Texture* texture, Access access, Part part = Part.init)
    {
        auto command = textures(texture);
        command.stage = Stage.transfer;
        command.access = access;
        command.part = part;
        return command;
    }

    Command source() => of(r.sourceTexture, Access.transferRead, partOf(r.sourceRegion));
    Command destination() => of(r.destinationTexture, Access.transferWrite, partOf(r.destinationRegion));
    switch (r.kind) with (CommandKind)
    {
    case barrier, copyMemory:
        return commandsOf(r);
    case initializeTexture:
        auto made = of(r.destinationTexture, Access.transferWrite);
        made.initializes = true;
        return [made];
    case copyMemoryToTexture:
        return [touch(r.source, Stage.transfer, Access.transferRead), destination()];
    case copyTextureToMemory:
        return [source(), touch(r.destination, Stage.transfer, Access.transferWrite)];
    case copyTexture, blitTexture:
        return [source(), destination()];
    default:
        return null;
    }
}

/// A volume has one layer, whatever depths are named (RHI-D253).
private Part partOf(ref const TextureRegion region) @safe pure nothrow @nogc
    => Part(region.mipLevel, 1, region.baseSlice, region.sliceCount);

/// A copy touches every slice its region names.
@("rhi.vulkan.accesses.slices")
@safe pure nothrow @nogc unittest
{
    const region = TextureRegion(mipLevel: 1, baseSlice: 2, sliceCount: 3);
    assert(partOf(region) == Part(1, 1, 2, 3));
}

/// When a pass accesses its attachments.
enum Moment : ubyte
{
    begin, /// Each is loaded, cleared or discarded.
    draw, /// A draw writes each colour, without a blend that reads it.
    end, /// Each is stored or discarded.
}

/// The attachment accesses of a pass, or of one segment of it: the operations of
/// RHC3, made once in a suspended pass, and a draw's. `attached` gives the bytes
/// and the number of a view's texture.
Command[] accessesOf(ref const RenderPassRecord pass, Moment moment, scope Command delegate(const RenderView*) attached)
{
    Command[] all;
    if (moment == Moment.begin && pass.resumes || moment == Moment.end && pass.suspends)
        return all;

    void add(const RenderView* view, Stage stage, Access access)
    {
        auto command = attached(view);
        const part = st(cast(RenderView*) view).part;
        command.stage = stage;
        command.access = access;
        command.part = Part(part.mipLevel, 1, part.layer, 1);
        command.inPass = moment == Moment.begin && all.length == 0 ? InPass.first : InPass.later;
        all ~= command;
    }

    foreach (ref color; pass.colors[0 .. pass.colorCount])
        add(color.view, Stage.colorOutput,
            moment == Moment.begin && color.load == LoadOp.load ? Access.colorRead : Access.colorWrite);
    const deep = &pass.depthStencil;
    if (deep.view is null)
        return all;
    assert(moment != Moment.draw, "no trace draws with depth");
    const has = getTextureFormatInfo(st(cast(RenderView*) deep.view).format);
    Access access;
    foreach (load; [has.depth ? deep.depthLoad : deep.stencilLoad, has.stencil ? deep.stencilLoad : deep.depthLoad])
        access |= moment == Moment.begin && load == LoadOp.load ? Access.depthStencilRead : Access.depthStencilWrite;
    add(deep.view, Stage.depthStencilTests, access);
    return all;
}

/**
Whether the passes that `buffers`, submitted together, suspend break RHC5's
chain: one that suspends is followed at once by one that resumes it, of the same
description, and none is resumed or left otherwise. It is one error however many
there are. The debug mode's to report (RHI-D255); no driver is given one.
*/
bool breaksChain(const(CommandBuffer*)[] buffers)
{
    import sparkles.rhi.vulkan.commands : recordsOf;

    bool suspended;
    const(RenderPassRecord)* last;
    foreach (buffer; buffers)
        foreach (ref record; recordsOf(cast(CommandBuffer*) buffer))
            if (record.kind == CommandKind.beginRenderPass)
            {
                if (record.pass.resumes != suspended || suspended && !alike(*last, record.pass))
                    return true;
                last = &record.pass;
                suspended = false;
            }
            else if (suspended)
                return true;
            else if (record.kind == CommandKind.endRenderPass)
                suspended = last.suspends;
    return suspended;
}

/// Whether two segments have one description: what RHC3 ignores of it, and what
/// makes them segments, apart.
private bool alike(ref const RenderPassRecord a, ref const RenderPassRecord b)
{
    static bool operations(LoadOp load, LoadOp other, StoreOp store, StoreOp otherStore, const(float)[] clear,
        const(float)[] otherClear)
        => load == other && store == otherStore
            && (load != LoadOp.clear || cast(const(uint)[]) clear == cast(const(uint)[]) otherClear);

    if (a.offset != b.offset || a.extent != b.extent || a.colorCount != b.colorCount
            || a.depthStencil.view !is b.depthStencil.view)
        return false;
    foreach (i, ref color; a.colors[0 .. a.colorCount])
    {
        const other = &b.colors[i];
        if (color.view !is other.view
                || !operations(color.load, other.load, color.store, other.store, color.clear[], other.clear[]))
            return false;
    }
    if (a.depthStencil.view is null)
        return true;
    const has = getTextureFormatInfo(st(cast(RenderView*) a.depthStencil.view).format);
    const d = &a.depthStencil, e = &b.depthStencil;
    return (!has.depth || operations(d.depthLoad, e.depthLoad, d.depthStore, e.depthStore, (&d.depthClear)[0 .. 1],
            (&e.depthClear)[0 .. 1]))
        && (!has.stencil || d.stencilLoad == e.stencilLoad && d.stencilStore == e.stencilStore
            && (d.stencilLoad != LoadOp.clear || d.stencilClear == e.stencilClear));
}
