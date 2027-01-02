/**
Render views, and the commands that initialize, copy and scale textures
($(LINK2 ../../../../../docs/specs/rhi/memory.md, memory), RHM8 and RHM9;
$(LINK2 ../../../../../docs/specs/rhi/commands.md, commands), RHC7;
$(LINK2 ../../../../../docs/specs/rhi/SPEC.md, specification), RHG10 and RHG11).

Every texture stays in the general layout from its first use on (RHS6), so no
command here changes a layout but the one that gives a texture that first use.
*/
module sparkles.rhi.vulkan.textures;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.format : Format, getTextureFormatInfo;
import sparkles.rhi.host : make, Pinned, unmake;
import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.region : blitPairs, copiesWithMemory, copyPairs, mipExtent, pairError, regionError, texelLayout;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.commands : keep, naming, poison, reserve;
import sparkles.rhi.vulkan.convert : aspectsOf, toVk;
import sparkles.rhi.vulkan.flags : VK_ACCESS_2_TRANSFER_WRITE_BIT, VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

// ---------------------------------------------------------------------------
// Render views

/// A view keeps what a pass needs of its texture, and reads nothing of it later.
RenderView* createRenderView(Texture* texture, ref const RenderViewDesc desc)
{
    const pinned = Pinned.enter();
    if (texture is null)
        return null;
    auto source = st(texture);
    auto d = source.device;
    enum call = "createRenderView";
    const inside = enter(*d, source.uses); // until the call returns (RHQ16)
    if (inside.lost)
        return lostNull!RenderView(*d, call);
    pass!"viewCreating"(*d);
    enum attached = TextureUsage.colorAttachment | TextureUsage.depthStencilAttachment;
    if (!(source.desc.usage & attached))
        return refused!RenderView(*d, call, GpuError.invalidArgument, "the texture has no attachment usage");
    const volume = source.desc.type == TextureType.threeD;
    const extent = mipExtent(source.desc.extent, desc.mipLevel);
    // A volume's slices at a level are its depth there.
    if (desc.mipLevel >= source.desc.mipLevels || desc.slice >= (volume ? extent.z : source.desc.slices))
        return refused!RenderView(*d, call, GpuError.invalidArgument, "no such level or slice");
    auto state = make!RenderViewState();
    auto part = make!NativeView();
    if (state is null || part is null)
    {
        unmake(state);
        unmake(part);
        return hostFull!RenderView(*d, call);
    }
    part.part.release = &releaseView;
    auto info = vkInfo(VkImageViewCreateInfo(image: source.native.image,
        viewType: source.desc.type == TextureType.oneD ? VK_IMAGE_VIEW_TYPE_1D : VK_IMAGE_VIEW_TYPE_2D,
        format: toVk(source.desc.format),
        subresourceRange: VkImageSubresourceRange(aspectsOf(source.desc.format), desc.mipLevel, 1, desc.slice, 1)));
    if (creationError(*d, native!"CreateImageView"(*d, d.handle, &info, null, &part.view), "vkCreateImageView"))
    {
        discard(*d, &part.part, pinned);
        unmake(state);
        return null;
    }
    state.device = d;
    state.native = part;
    state.format = source.desc.format;
    state.extent = Uint32x2(extent.x, extent.y);
    state.part = Subresource(source, desc.mipLevel, volume ? 0 : desc.slice);
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return cast(RenderView*) state;
}

private void releaseView(ref DeviceState d, NativePart* part)
{
    auto view = cast(NativeView*) part;
    if (view.view !is null)
        native!"DestroyImageView"(d, d.handle, view.view, null);
    unmake(view);
}

void destroyRenderView(RenderView* view)
{
    auto state = st(view);
    if (state is null)
        return;
    const pinned = Pinned.enter();
    state.uses.drain(); // a recording that names it may be inside (RHQ16)
    releaseNative(*state.device, &state.native.part, pinned);
    unmake(state);
}

// ---------------------------------------------------------------------------
// First use

/**
Counts as a transfer write of every subresource: what came before it is ordered
by a barrier to the transfer stage, and what comes after needs one from it. So
both scopes are that stage and nothing more, and the first names no access: a
program that forgets either barrier is seen by synchronization validation (RHM8).
*/
void initializeTexture(CommandBuffer* commands, Texture* texture)
{
    auto t = st(texture);
    naming!"initializeTexture"(commands, (ref BufferState buffer) {
        if (!reserve(buffer))
            return;
        keep(buffer, () => CommandRecord(kind: CommandKind.initializeTexture, destinationTexture: texture));
        auto first = vkInfo(VkImageMemoryBarrier2(srcStageMask: VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
            srcAccessMask: 0, dstStageMask: VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
            dstAccessMask: VK_ACCESS_2_TRANSFER_WRITE_BIT, oldLayout: VK_IMAGE_LAYOUT_UNDEFINED,
            newLayout: VK_IMAGE_LAYOUT_GENERAL, srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
            dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED, image: t.native.image,
            subresourceRange: VkImageSubresourceRange(aspectsOf(t.desc.format), 0, VK_REMAINING_MIP_LEVELS,
                0, VK_REMAINING_ARRAY_LAYERS)));
        auto dependency = vkInfo(VkDependencyInfo(imageMemoryBarrierCount: 1, pImageMemoryBarriers: &first));
        native!"CmdPipelineBarrier2"(*buffer.pool.device, buffer.handle, &dependency);
    }, t);
}

// ---------------------------------------------------------------------------
// Copies

private VkImageSubresourceLayers layersOf(ref const TextureState t, ref const TextureRegion region)
    => VkImageSubresourceLayers(aspectsOf(t.desc.format), region.mipLevel, region.baseSlice, region.sliceCount);

private VkOffset3D offsetOf(Uint32x3 at) => VkOffset3D(cast(int) at.x, cast(int) at.y, cast(int) at.z);

private VkExtent3D extentOf(Uint32x3 size) => VkExtent3D(size.x, size.y, size.z);

/// What the device does with a texture's format.
private FormatUse usesOf(ref const DeviceState d, ref const TextureState t)
    => d.caps.formatUses(t.desc.format, t.desc.type);

/// In how many blocks the queue of `buffer` copies (RHG10).
private Uint32x3 granularityOf(ref const BufferState buffer)
    => buffer.pool.device.caps.queueBuffer[buffer.pool.queue].copyGranularity;

/// The one body of the two copies between memory and a texture.
private void copyWithMemory(string call)(CommandBuffer* commands, Texture* texture, ref const TextureRegion region,
    GpuRange memory, MemoryLayout layout)
{
    enum up = call == "copyMemoryToTexture";
    auto t = st(texture);
    naming!call(commands, (ref BufferState buffer) {
        auto d = buffer.pool.device;
        if (!copiesWithMemory(usesOf(*d, *t)))
            return poison(commands, GpuError.invalidArgument, call ~ ": the texture's format is not copied");
        if (const why = regionError(t.desc, region, granularityOf(buffer)))
            return poison(commands, GpuError.invalidArgument, call ~ ": ", why);
        const texels = texelLayout(t.desc.format, region.extent, region.sliceCount, layout, memory.size);
        if (texels.error !is null)
            return poison(commands, GpuError.invalidArgument, call ~ ": ", texels.error);
        if (!reserve(buffer))
            return;
        keep(buffer, () => up
            ? CommandRecord(kind: CommandKind.copyMemoryToTexture, source: memory, layout: layout,
                destinationTexture: texture, destinationRegion: region)
            : CommandRecord(kind: CommandKind.copyTextureToMemory, destination: memory, layout: layout,
                sourceTexture: texture, sourceRegion: region));
        auto copied = vkInfo(VkDeviceMemoryImageCopyKHR(addressFlags: VK_ADDRESS_COMMAND_FULLY_BOUND_BIT_KHR,
            addressRowLength: texels.rowLength, addressImageHeight: texels.imageHeight,
            imageSubresource: layersOf(*t, region), imageLayout: VK_IMAGE_LAYOUT_GENERAL,
            imageOffset: offsetOf(region.offset), imageExtent: extentOf(region.extent)));
        copied.addressRange.address = memory.address;
        copied.addressRange.size = memory.size;
        auto info = vkInfo(VkCopyDeviceMemoryImageInfoKHR(image: t.native.image, regionCount: 1, pRegions: &copied));
        native!(up ? "CmdCopyMemoryToImageKHR" : "CmdCopyImageToMemoryKHR")(*d, buffer.handle, &info);
    }, t);
}

void copyMemoryToTexture(CommandBuffer* commands, Texture* destination, ref const TextureRegion region,
    GpuRange source, MemoryLayout layout)
    => copyWithMemory!"copyMemoryToTexture"(commands, destination, region, source, layout);

void copyTextureToMemory(CommandBuffer* commands, GpuRange destination, Texture* source,
    ref const TextureRegion region, MemoryLayout layout)
    => copyWithMemory!"copyTextureToMemory"(commands, source, region, destination, layout);

/// A copy between textures is a transfer of bits, and a blit of colours.
void copyTexture(CommandBuffer* commands, Texture* destination, ref const TextureRegion destinationRegion,
    Texture* source, ref const TextureRegion sourceRegion)
{
    auto to = st(destination), from = st(source);
    naming!"copyTexture"(commands, (ref BufferState buffer) {
        auto d = buffer.pool.device;
        if (!copyPairs(from.desc.format, usesOf(*d, *from), to.desc.format, usesOf(*d, *to)))
            return poison(commands, GpuError.invalidArgument, "copyTexture: no copy pairs the two formats");
        if (const why = pairError(to.desc, destinationRegion, from.desc, sourceRegion, to is from, blit: false,
                granularityOf(buffer)))
            return poison(commands, GpuError.invalidArgument, "copyTexture: ", why);
        if (!reserve(buffer))
            return;
        keep(buffer, () => CommandRecord(kind: CommandKind.copyTexture, sourceTexture: source,
            destinationTexture: destination, sourceRegion: sourceRegion, destinationRegion: destinationRegion));
        auto region = vkInfo(VkImageCopy2(srcSubresource: layersOf(*from, sourceRegion),
            srcOffset: offsetOf(sourceRegion.offset), dstSubresource: layersOf(*to, destinationRegion),
            dstOffset: offsetOf(destinationRegion.offset), extent: extentOf(sourceRegion.extent)));
        auto info = vkInfo(VkCopyImageInfo2(srcImage: from.native.image, srcImageLayout: VK_IMAGE_LAYOUT_GENERAL,
            dstImage: to.native.image, dstImageLayout: VK_IMAGE_LAYOUT_GENERAL, regionCount: 1, pRegions: &region));
        native!"CmdCopyImage2"(*d, buffer.handle, &info);
    }, to, from);
}

/// ditto
void blitTexture(CommandBuffer* commands, Texture* destination, ref const TextureRegion destinationRegion,
    Texture* source, ref const TextureRegion sourceRegion, Filter filter)
{
    auto to = st(destination), from = st(source);
    naming!"blitTexture"(commands, (ref BufferState buffer) {
        auto d = buffer.pool.device;
        if (!blitPairs(from.desc.format, usesOf(*d, *from), to.desc.format, usesOf(*d, *to), filter))
            return poison(commands, GpuError.invalidArgument,
                "blitTexture: no blit pairs the two formats with this filter");
        if (const why = pairError(to.desc, destinationRegion, from.desc, sourceRegion, to is from, blit: true))
            return poison(commands, GpuError.invalidArgument, "blitTexture: ", why);
        if (!reserve(buffer))
            return;
        keep(buffer, () => CommandRecord(kind: CommandKind.blitTexture, sourceTexture: source,
            destinationTexture: destination, sourceRegion: sourceRegion, destinationRegion: destinationRegion,
            filter: filter));

        static VkOffset3D[2] corners(ref const TextureRegion r)
            => [offsetOf(r.offset), offsetOf(Uint32x3(r.offset.x + r.extent.x, r.offset.y + r.extent.y,
                r.offset.z + r.extent.z))];

        auto region = vkInfo(VkImageBlit2(srcSubresource: layersOf(*from, sourceRegion),
            srcOffsets: corners(sourceRegion), dstSubresource: layersOf(*to, destinationRegion),
            dstOffsets: corners(destinationRegion)));
        auto info = vkInfo(VkBlitImageInfo2(srcImage: from.native.image, srcImageLayout: VK_IMAGE_LAYOUT_GENERAL,
            dstImage: to.native.image, dstImageLayout: VK_IMAGE_LAYOUT_GENERAL, regionCount: 1, pRegions: &region,
            filter: filter == Filter.linear ? VK_FILTER_LINEAR : VK_FILTER_NEAREST));
        native!"CmdBlitImage2"(*d, buffer.handle, &info);
    }, to, from);
}
