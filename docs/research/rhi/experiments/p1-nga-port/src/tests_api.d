/**
Port of `tests/api_test.cpp`'s checks that apply to P1's subset: opaque
handles, enum widths and values, the format table, and every descriptor's
defaults. The C++ test is almost entirely `static_assert`; so is this one.
Layouts (`sizeof`/`offsetof`) are asserted next to the declarations, in
$(MREF nga, api). The C++ concept checks on `Span`/`ByteSpan` conversions have
no counterpart: D slices are built in.
*/
module tests_api;

import nga;

// Opaque handles: incomplete types, as in the header.
static foreach (H; [`Device`, `CommandPool`, `Texture`, `RenderView`, `PSO`, `CommandBuffer`,
        `TimelineSemaphore`, `GpuHeapOwner`, `TextureHeapOwner`, `TextureDescriptorHeap`, `SamplerDescriptorHeap`])
    static assert(!__traits(compiles, mixin(H ~ ".sizeof")), H ~ " must stay opaque");

// Underlying types.
static assert(is(GpuError Base == enum) && is(typeof(GpuError.none + 0) == int)); // promoted
static assert(GpuError.sizeof == 1 && MemoryType.sizeof == 1 && Format.sizeof == 1 && TextureType.sizeof == 1);
static assert(TextureUsage.sizeof == 4 && TextureDescriptorType.sizeof == 1 && Stage.sizeof == 8 && Access.sizeof == 8);
static assert(RenderingFlags.sizeof == 4 && IndexType.sizeof == 1 && LoadOp.sizeof == 1 && StoreOp.sizeof == 1);

// Values.
static assert(GpuError.none == 0 && GpuError.unsupported == 1 && GpuError.deviceLost == 2
    && GpuError.driverError == 3 && GpuError.outOfMemory == 4);
static assert(Stage.task == (1UL << 3) && Stage.allCommands == (1UL << 11));

// Every concrete format, in declaration order, has a non-empty block.
private bool validTextureFormats()
{
    foreach (value; 0 .. Format.undefined)
    {
        const info = getTextureFormatInfo(cast(Format) value);
        if (info.blockExtent.x == 0 || info.blockExtent.y == 0 || info.bytesPerBlock == 0)
            return false;
    }
    return true;
}

static assert(Format.undefined == 47);
static assert(validTextureFormats());
static assert(getTextureFormatInfo(Format.bc6hUfloat).blockExtent.x == 4
    && getTextureFormatInfo(Format.bc6hUfloat).blockExtent.y == 4
    && getTextureFormatInfo(Format.bc6hUfloat).bytesPerBlock == 16);
static assert(getTextureFormatInfo(Format.bc6hSfloat).bytesPerBlock == 16);

// Defaults.
private enum caps = DeviceCaps.init;
static assert(caps.queueCount == 0 && caps.copyTextureGranularity == Uint32x3(1, 1, 1) && caps.deviceName is null
    && caps.maxPushDataSize == 0 && caps.textureHeapAlignment == 0 && !caps.textureCompressionBc
    && !caps.textureCompressionAstc && !caps.storageInputOutput16 && !caps.indirectMeshDraw);
static assert(DeviceInit.init.device is null && DeviceInit.init.error == GpuError.none);
private enum deviceDesc = DeviceDesc.init;
static assert(deviceDesc.window is null && deviceDesc.swapchainFormat == Format.undefined
    && deviceDesc.desiredSwapchainImageCount == 2 && deviceDesc.desiredQueueCount == 1
    && !deviceDesc.steamOverlayCompatibility && deviceDesc.desiredComputeQueueCount == 0
    && deviceDesc.desiredCopyQueueCount == 0 && deviceDesc.timestampQueryCount == 256);
private enum texture = TextureDesc.init;
static assert(texture.type == TextureType.twoD && texture.extent == Uint32x3(1, 1, 1) && texture.mipLevels == 1
    && texture.layerCount == 1 && texture.format == Format.rgba8Unorm && !texture.mutableFormat
    && texture.usage == TextureUsage.sampled);
static assert(TextureDesc(mutableFormat: true).mutableFormat);
static assert(RenderViewDesc.init == RenderViewDesc(0, 0));
static assert(TextureDescriptorDesc.init.format == Format.undefined
    && TextureDescriptorDesc.init.aspect == TextureAspect.automatic && TextureDescriptorDesc.init.mipCount == 0
    && TextureDescriptorDesc.init.layerCount == 0);
static assert(TextureCopyDesc.init == TextureCopyDesc(0, 0, 0, Uint32x3(0, 0, 0), Uint32x3(0, 0, 0), 0, 0));
private enum sampler = SamplerDesc.init;
static assert(sampler.minFilter == Filter.linear && sampler.magFilter == Filter.linear
    && sampler.mipFilter == Filter.linear && sampler.addressU == AddressMode.repeat
    && sampler.addressV == AddressMode.repeat && sampler.addressW == AddressMode.repeat
    && !sampler.anisotropic && !sampler.compareEnabled && sampler.compare == CompareOp.lessEqual);
static assert(BlendComponentState.init == BlendComponentState(BlendFactor.one, BlendFactor.zero, BlendOp.add));
static assert(ColorTargetDesc.init.format == Format.undefined && !ColorTargetDesc.init.blend.enabled
    && ColorTargetDesc.init.writeMask == 0xf);
static assert(RasterizationState.init == RasterizationState(CullMode.none, 0, 0, 0));
static assert(Viewport.init == Viewport(0, 0, 1, 1, 0, 1));
static assert(Scissor.init == Scissor(0, 0, 1, 1));
static assert(StencilFaceState.init == StencilFaceState(CompareOp.always, StencilOp.keep, StencilOp.keep, StencilOp.keep, 0));
static assert(!DepthStencilState.init.depthTest && !DepthStencilState.init.depthWrite
    && DepthStencilState.init.depthCompare == CompareOp.lessEqual && !DepthStencilState.init.stencilTest
    && DepthStencilState.init.stencilReadMask == 0xff && DepthStencilState.init.stencilWriteMask == 0xff);
static assert(ShaderStage.init.code is null && ShaderStage.init.threadgroupSize == Uint32x3(1, 1, 1));
static assert(GraphicsPSODesc.init.colorTargets.length == 0 && GraphicsPSODesc.init.depthFormat == Format.undefined
    && GraphicsPSODesc.init.stencilFormat == Format.undefined);
static assert(ColorAttachment.init.renderView is null && ColorAttachment.init.load == LoadOp.load
    && ColorAttachment.init.store == StoreOp.store && ColorAttachment.init.clear == ClearColor(0, 0, 0, 1));
static assert(DepthAttachment.init.clear == 1.0f && StencilAttachment.init.clear == 0);

@("nga.api.defaultEntryPointIsMain")
@system pure nothrow @nogc unittest
{
    // A runtime check: `entryPoint` is a C string, as `const char*` is.
    const ep = ShaderStage.init.entryPoint;
    assert(ep[0] == 'm' && ep[1] == 'a' && ep[2] == 'i' && ep[3] == 'n' && ep[4] == '\0');
}
