/**
Hand-declared Objective-C bindings for the part of Metal 4 (and of Foundation,
libdispatch and the Mach/OS runtime) that the Metal backend calls.

There is no Metal binding to generate from: Metal is an Objective-C API, and
ImportC does not read Objective-C headers. So each declaration below was
copied by hand from the macOS 27.2 SDK's `Metal.framework/Headers`
(Xcode 27.2), in the shape `libs/wsi/…/platform/appkit.d` uses for AppKit:
LDC's `extern (Objective-C)` with an explicit `@selector` per method.

- A *protocol* (`id<MTLDevice>`, `id<MTL4CommandBuffer>` …) is an `extern
    interface`. A reference of that type is the `id` itself, and a call is one
    `objc_msgSend`, as in Objective-C.
- A Metal *class* (`MTLHeapDescriptor`, `MTL4RenderPassDescriptor` …) is an
    `extern interface` too, created with `create!T` (`[T new]` on the class
    looked up by name), because an `extern class` links against the class
    symbol, and Nix's Apple SDK, which the dev shell links with, predates
    Metal 4. Foundation's classes (`NSString`, `NSError`, `NSData`) stay
    `extern class`.
- Conversions between `id` types go through `as!T` (a reinterpreting cast),
    never a D interface cast.
- A property is a getter selector and a `set…:` selector.
- Enum values are copied from the headers; only those the backend uses.

Every declaration is `nothrow @nogc`: Objective-C exceptions are not D
exceptions, and Metal reports failures through `NSError` and `nil`.
*/
module nga.metal.bindings;

version (OSX):

import core.attribute : selector;

// ---------------------------------------------------------------------------
// Scalar types and plain structs (MTLTypes.h, MTLRenderCommandEncoder.h …)

alias NSUInteger = ulong;
alias NSInteger = long;
alias MTLGPUAddress = ulong;

struct NSRange { NSUInteger location, length; }
struct MTLSize { NSUInteger width, height, depth; }
struct MTLOrigin { NSUInteger x, y, z; }
struct MTLSizeAndAlign { NSUInteger size, align_; }
struct MTLResourceID { ulong _impl; }
struct MTLViewport { double originX, originY, width, height, znear, zfar; }
struct MTLScissorRect { NSUInteger x, y, width, height; }
struct MTLClearColor { double red, green, blue, alpha; }
struct MTL4TimestampHeapEntry { ulong timestamp; }
/// `MTLDrawPrimitivesIndirectArguments`, `MTLDrawIndexedPrimitivesIndirectArguments`:
/// only their sizes are used (default indirect strides).
enum uint mtlDrawPrimitivesIndirectArgumentsSize = 16;
enum uint mtlDrawIndexedPrimitivesIndirectArgumentsSize = 20; /// ditto

// ---------------------------------------------------------------------------
// Enumerations (values from the SDK headers)

enum : ulong
{
    MTLStageVertex = 1 << 0,
    MTLStageFragment = 1 << 1,
    MTLStageTile = 1 << 2,
    MTLStageObject = 1 << 3,
    MTLStageMesh = 1 << 4,
    MTLStageDispatch = 1 << 27,
    MTLStageBlit = 1 << 28,
    MTLStageAll = long.max,
}

enum : ulong
{
    MTLRenderStageVertex = 1 << 0,
    MTLRenderStageFragment = 1 << 1,
    MTLRenderStageTile = 1 << 2,
    MTLRenderStageObject = 1 << 3,
    MTLRenderStageMesh = 1 << 4,
}

enum : ulong { MTL4VisibilityOptionNone = 0, MTL4VisibilityOptionDevice = 1 }
enum : ulong { MTL4RenderEncoderOptionNone = 0, MTL4RenderEncoderOptionSuspending = 1, MTL4RenderEncoderOptionResuming = 2 }
enum : long { MTL4TimestampGranularityRelaxed = 0, MTL4TimestampGranularityPrecise = 1 }
enum : long { MTL4CounterHeapTypeInvalid = 0, MTL4CounterHeapTypeTimestamp = 1 }
enum : long { MTL4BlendStateDisabled = 0, MTL4BlendStateEnabled = 1 }

enum : long { MTLGPUFamilyApple7 = 1007, MTLGPUFamilyApple9 = 1009, MTLGPUFamilyMetal4 = 5002 }

enum : ulong
{
    MTLResourceCPUCacheModeWriteCombined = 1 << 0,
    MTLResourceStorageModeShared = 0 << 4,
    MTLResourceStorageModePrivate = 2 << 4,
    MTLResourceHazardTrackingModeUntracked = 1 << 8,
}
enum : ulong { MTLStorageModeShared = 0, MTLStorageModePrivate = 2 }
enum : ulong { MTLHazardTrackingModeUntracked = 1 }
enum : long { MTLHeapTypePlacement = 1 }

enum : ulong
{
    MTLTextureType1D = 0,
    MTLTextureType2D = 2,
    MTLTextureType2DArray = 3,
    MTLTextureTypeCube = 5,
    MTLTextureTypeCubeArray = 6,
    MTLTextureType3D = 7,
}

enum : ulong
{
    MTLTextureUsageUnknown = 0,
    MTLTextureUsageShaderRead = 1,
    MTLTextureUsageShaderWrite = 2,
    MTLTextureUsageRenderTarget = 4,
    MTLTextureUsagePixelFormatView = 0x10,
}

/// `MTLPixelFormat`.
enum MTLPixelFormat : ulong
{
    invalid = 0,
    r8Unorm = 10,
    r8UnormSrgb = 11,
    r8Uint = 13,
    r16Unorm = 20,
    r16Uint = 23,
    r16Float = 25,
    rg8Unorm = 30,
    rg8UnormSrgb = 31,
    rg8Uint = 33,
    b5g6r5Unorm = 40,
    a1bgr5Unorm = 41,
    abgr4Unorm = 42,
    r32Uint = 53,
    r32Float = 55,
    rg16Unorm = 60,
    rg16Uint = 63,
    rg16Float = 65,
    rgba8Unorm = 70,
    rgba8UnormSrgb = 71,
    rgba8Uint = 73,
    bgra8Unorm = 80,
    bgra8UnormSrgb = 81,
    rgb10a2Unorm = 90,
    rg11b10Float = 92,
    rg32Uint = 103,
    rg32Float = 105,
    rgba16Unorm = 110,
    rgba16Uint = 113,
    rgba16Float = 115,
    rgba32Uint = 123,
    rgba32Float = 125,
    bc3Rgba = 134,
    bc3RgbaSrgb = 135,
    bc5RgUnorm = 142,
    bc6hRgbFloat = 150,
    bc6hRgbUfloat = 151,
    bc7RgbaUnorm = 152,
    bc7RgbaUnormSrgb = 153,
    eacRg11Unorm = 174,
    astc4x4Srgb = 186,
    astc4x4Ldr = 204,
    depth16Unorm = 250,
    depth32Float = 252,
    stencil8 = 253,
    depth32FloatStencil8 = 255,
    x32Stencil8 = 261,
}

enum : ulong { MTLSamplerMinMagFilterNearest = 0, MTLSamplerMinMagFilterLinear = 1 }
enum : ulong { MTLSamplerMipFilterNotMipmapped = 0, MTLSamplerMipFilterNearest = 1, MTLSamplerMipFilterLinear = 2 }
enum : ulong { MTLSamplerAddressModeClampToEdge = 0, MTLSamplerAddressModeRepeat = 2, MTLSamplerAddressModeMirrorRepeat = 3 }
enum : ulong { MTLCompareFunctionNever = 0, MTLCompareFunctionAlways = 7 }

enum : ulong
{
    MTLBlendFactorZero = 0,
    MTLBlendFactorOne = 1,
    MTLBlendFactorSourceColor = 2,
    MTLBlendFactorOneMinusSourceColor = 3,
    MTLBlendFactorSourceAlpha = 4,
    MTLBlendFactorOneMinusSourceAlpha = 5,
    MTLBlendFactorDestinationColor = 6,
    MTLBlendFactorOneMinusDestinationColor = 7,
    MTLBlendFactorDestinationAlpha = 8,
    MTLBlendFactorOneMinusDestinationAlpha = 9,
    MTLBlendFactorSourceAlphaSaturated = 10,
}

enum : ulong { MTLPrimitiveTypeTriangle = 3 }
enum : ulong { MTLPrimitiveTopologyClassTriangle = 3 }
enum : ulong { MTLIndexTypeUInt16 = 0, MTLIndexTypeUInt32 = 1 }
enum : ulong { MTLCullModeNone = 0, MTLCullModeFront = 1, MTLCullModeBack = 2 }
enum : ulong { MTLWindingClockwise = 0, MTLWindingCounterClockwise = 1 }
enum : ulong { MTLLoadActionDontCare = 0, MTLLoadActionLoad = 1, MTLLoadActionClear = 2 }
enum : ulong { MTLStoreActionDontCare = 0, MTLStoreActionStore = 1 }

// ---------------------------------------------------------------------------
// C entry points: Metal, the Objective-C runtime, libdispatch, Mach, os

alias dispatch_queue_t = void*;
alias dispatch_data_t = void*;

struct mach_timebase_info_data_t { uint numer, denom; }
struct os_unfair_lock { uint opaque; }

extern (C) nothrow @nogc
{
    MTLDevice MTLCreateSystemDefaultDevice();

    void* objc_getClass(const(char)* name);
    void* objc_autoreleasePoolPush();
    void objc_autoreleasePoolPop(void* token);

    void* dispatch_queue_attr_make_with_autorelease_frequency(void* attr, ulong frequency);
    dispatch_queue_t dispatch_queue_create(const(char)* label, void* attr);
    dispatch_data_t dispatch_data_create(const(void)* buffer, size_t size, dispatch_queue_t queue, void* destructor);
    void dispatch_release(void* object);

    int mach_timebase_info(mach_timebase_info_data_t* info);

    /// P9: the class of a block with static storage.
    extern __gshared void*[32] _NSConcreteGlobalBlock;
    int usleep(uint microseconds);

    void os_unfair_lock_lock(os_unfair_lock* lock);
    void os_unfair_lock_unlock(os_unfair_lock* lock);
}

/// `DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM`; with a null (serial) attribute,
/// `DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL`.
enum ulong dispatchAutoreleaseFrequencyWorkItem = 1;

/// `@autoreleasepool { … }` as a scope guard: `auto pool = AutoreleasePool.push();`.
struct AutoreleasePool
{
    private void* token;
    @disable this(this);
    static AutoreleasePool push() nothrow @nogc @system => AutoreleasePool(objc_autoreleasePoolPush());
    ~this() nothrow @nogc @system { if (token) objc_autoreleasePoolPop(token); }
}

/// `[T new]` for the Objective-C class named like `T`: a +1 object; release it.
T create(T)() @system nothrow @nogc
{
    void* cls = objc_getClass(__traits(identifier, T).ptr);
    assert(cls, "Objective-C class " ~ __traits(identifier, T) ~ " not found: Metal 4 (macOS 26) is required");
    return as!T(as!ObjCClass(cls).new_());
}

/// An Objective-C object pointer as an `id` of another protocol or class:
/// Objective-C's implicit conversions between `id<P>` types, spelled out.
T as(T, S)(S object) @system pure nothrow @nogc => cast(T) cast(void*) object;

// ---------------------------------------------------------------------------
// Objective-C classes and protocols

extern (Objective-C):

/// The root protocol every Metal object answers.
extern interface NSObjectProtocol
{
    nothrow @nogc:
    void release() @selector("release");
    NSObjectProtocol retain() @selector("retain");
}

extern class NSObject
{
    nothrow @nogc:
    void release() @selector("release");
    NSObject retain() @selector("retain");
}

extern class NSString : NSObject
{
    nothrow @nogc:
    static NSString stringWithUTF8String(const(char)* text) @selector("stringWithUTF8String:");
    const(char)* UTF8String() @selector("UTF8String");
}

extern class NSError : NSObject
{
    nothrow @nogc:
    NSString localizedDescription() @selector("localizedDescription");
}

extern class NSData : NSObject
{
    nothrow @nogc:
    NSUInteger length() @selector("length");
    const(void)* bytes() @selector("bytes");
}

// Resources ----------------------------------------------------------------

/// `MTLAllocation`: what a residency set holds (heaps, buffers, textures,
/// pipeline states).
extern interface MTLAllocation : NSObjectProtocol
{
}

extern interface MTLBuffer : MTLAllocation
{
    nothrow @nogc:
    MTLGPUAddress gpuAddress() @selector("gpuAddress");
    void* contents() @selector("contents");
}

extern interface MTLTexture : MTLAllocation
{
    nothrow @nogc:
    ulong textureType() @selector("textureType");
    NSUInteger width() @selector("width");
    NSUInteger height() @selector("height");
}

extern interface MTLHeap : MTLAllocation
{
    nothrow @nogc:
    MTLBuffer newBufferWithLength(NSUInteger length, ulong options, NSUInteger offset)
        @selector("newBufferWithLength:options:offset:");
    MTLTexture newTextureWithDescriptor(MTLTextureDescriptor descriptor, NSUInteger offset)
        @selector("newTextureWithDescriptor:offset:");
}

extern interface MTLSamplerState : NSObjectProtocol
{
    nothrow @nogc:
    MTLResourceID gpuResourceID() @selector("gpuResourceID");
}

extern interface MTLTextureViewPool : NSObjectProtocol
{
    nothrow @nogc:
    MTLResourceID baseResourceID() @selector("baseResourceID");
    MTLResourceID setTextureView(MTLTexture texture, MTLTextureViewDescriptor descriptor, NSUInteger index)
        @selector("setTextureView:descriptor:atIndex:");
    MTLResourceID copyResourceViewsFromPool(MTLTextureViewPool sourcePool, NSRange sourceRange, NSUInteger destinationIndex)
        @selector("copyResourceViewsFromPool:sourceRange:destinationIndex:");
}

extern interface MTLLibrary : NSObjectProtocol
{
}

extern interface MTLRenderPipelineState : MTLAllocation
{
}

extern interface MTLComputePipelineState : MTLAllocation
{
}

extern interface MTLDepthStencilState : NSObjectProtocol
{
}

extern interface MTLSharedEvent : NSObjectProtocol
{
    nothrow @nogc:
    ulong signaledValue() @selector("signaledValue");
    void setSignaledValue(ulong value) @selector("setSignaledValue:");
    bool waitUntilSignaledValue(ulong value, ulong milliseconds) @selector("waitUntilSignaledValue:timeoutMS:");
}

extern interface MTLResidencySet : NSObjectProtocol
{
    nothrow @nogc:
    void addAllocation(MTLAllocation allocation) @selector("addAllocation:");
    void removeAllocation(MTLAllocation allocation) @selector("removeAllocation:");
    void commit() @selector("commit");
}

extern interface MTL4CounterHeap : NSObjectProtocol
{
    nothrow @nogc:
    NSData resolveCounterRange(NSRange range) @selector("resolveCounterRange:");
}

// Commands -----------------------------------------------------------------

extern interface MTL4CommandAllocator : NSObjectProtocol
{
    nothrow @nogc:
    void reset() @selector("reset");
}

extern interface MTL4ArgumentTable : NSObjectProtocol
{
    nothrow @nogc:
    void setAddress(MTLGPUAddress address, NSUInteger index) @selector("setAddress:atIndex:");
}

extern interface MTL4CommandEncoder : NSObjectProtocol
{
    nothrow @nogc:
    void barrierAfterStages(ulong afterStages, ulong beforeQueueStages, ulong visibility)
        @selector("barrierAfterStages:beforeQueueStages:visibilityOptions:");
    void endEncoding() @selector("endEncoding");
}

extern interface MTL4ComputeCommandEncoder : MTL4CommandEncoder
{
    nothrow @nogc:
    void setArgumentTable(MTL4ArgumentTable table) @selector("setArgumentTable:");
    void setComputePipelineState(MTLComputePipelineState state) @selector("setComputePipelineState:");
    void dispatchThreadgroups(MTLSize groups, MTLSize threads) @selector("dispatchThreadgroups:threadsPerThreadgroup:");
    void dispatchThreadgroupsWithIndirectBuffer(MTLGPUAddress arguments, MTLSize threads)
        @selector("dispatchThreadgroupsWithIndirectBuffer:threadsPerThreadgroup:");
    void copyFromBuffer(MTLBuffer source, NSUInteger sourceOffset, MTLBuffer destination,
        NSUInteger destinationOffset, NSUInteger size)
        @selector("copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:");
    void copyFromBufferToTexture(MTLBuffer source, NSUInteger sourceOffset, NSUInteger bytesPerRow,
        NSUInteger bytesPerImage, MTLSize size, MTLTexture destination, NSUInteger slice, NSUInteger level,
        MTLOrigin origin)
        @selector("copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:");
    void copyFromTextureToBuffer(MTLTexture source, NSUInteger slice, NSUInteger level, MTLOrigin origin,
        MTLSize size, MTLBuffer destination, NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage)
        @selector("copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:");
}

extern interface MTL4RenderCommandEncoder : MTL4CommandEncoder
{
    nothrow @nogc:
    void setArgumentTable(MTL4ArgumentTable table, ulong stages) @selector("setArgumentTable:atStages:");
    void setRenderPipelineState(MTLRenderPipelineState state) @selector("setRenderPipelineState:");
    void setViewport(MTLViewport viewport) @selector("setViewport:");
    void setScissorRect(MTLScissorRect rect) @selector("setScissorRect:");
    void setCullMode(ulong mode) @selector("setCullMode:");
    void setFrontFacingWinding(ulong winding) @selector("setFrontFacingWinding:");
    void setDepthBias(float bias, float slopeScale, float clamp) @selector("setDepthBias:slopeScale:clamp:");
    void setDepthStencilState(MTLDepthStencilState state) @selector("setDepthStencilState:");
    void setStencilReferenceValues(uint front, uint back)
        @selector("setStencilFrontReferenceValue:backReferenceValue:");
    void drawPrimitives(ulong type, NSUInteger vertexStart, NSUInteger vertexCount, NSUInteger instanceCount,
        NSUInteger baseInstance) @selector("drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:");
    void drawIndexedPrimitives(ulong type, NSUInteger indexCount, ulong indexType, MTLGPUAddress indices,
        NSUInteger indicesLength, NSUInteger instanceCount, NSInteger baseVertex, NSUInteger baseInstance)
        @selector("drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferLength:instanceCount:baseVertex:baseInstance:");
    void drawPrimitivesIndirect(ulong type, MTLGPUAddress arguments) @selector("drawPrimitives:indirectBuffer:");
    void drawIndexedPrimitivesIndirect(ulong type, ulong indexType, MTLGPUAddress indices, NSUInteger indicesLength,
        MTLGPUAddress arguments)
        @selector("drawIndexedPrimitives:indexType:indexBuffer:indexBufferLength:indirectBuffer:");
    void writeTimestamp(long granularity, ulong afterStage, MTL4CounterHeap heap, NSUInteger index)
        @selector("writeTimestampWithGranularity:afterStage:intoHeap:atIndex:");
}

extern interface MTL4CommandBuffer : NSObjectProtocol
{
    nothrow @nogc:
    void beginCommandBufferWithAllocator(MTL4CommandAllocator allocator) @selector("beginCommandBufferWithAllocator:");
    void endCommandBuffer() @selector("endCommandBuffer");
    MTL4ComputeCommandEncoder computeCommandEncoder() @selector("computeCommandEncoder");
    MTL4RenderCommandEncoder renderCommandEncoderWithDescriptor(MTL4RenderPassDescriptor descriptor, ulong options)
        @selector("renderCommandEncoderWithDescriptor:options:");
    void writeTimestampIntoHeap(MTL4CounterHeap heap, NSUInteger index) @selector("writeTimestampIntoHeap:atIndex:");
}

/// P9: a layer's drawable, as the queue takes it (P9's `layer.d` has the rest).
extern interface MTLDrawable : NSObjectProtocol
{
}

/// P9: what Metal reports once a commit has ended.
extern interface MTL4CommitFeedback : NSObjectProtocol
{
    nothrow @nogc:
    NSError error() @selector("error");
    double GPUStartTime() @selector("GPUStartTime");
    double GPUEndTime() @selector("GPUEndTime");
}

/// P9. `addFeedbackHandler:` takes a block.
extern interface MTL4CommitOptions : NSObjectProtocol
{
    nothrow @nogc:
    void addFeedbackHandler(void* block) @selector("addFeedbackHandler:");
}

extern interface MTL4CommandQueue : NSObjectProtocol
{
    nothrow @nogc:
    void commitWithOptions(const(void*)* buffers, NSUInteger count, MTL4CommitOptions options)
        @selector("commit:count:options:");
    void commit(const(void*)* buffers, NSUInteger count) @selector("commit:count:");
    void signalDrawable(MTLDrawable drawable) @selector("signalDrawable:"); // P9
    void waitForDrawable(MTLDrawable drawable) @selector("waitForDrawable:"); // P9
    void signalEvent(MTLSharedEvent event, ulong value) @selector("signalEvent:value:");
    void waitForEvent(MTLSharedEvent event, ulong value) @selector("waitForEvent:value:");
    void addResidencySet(MTLResidencySet set) @selector("addResidencySet:");
    void removeResidencySet(MTLResidencySet set) @selector("removeResidencySet:");
}

extern interface MTL4Compiler : NSObjectProtocol
{
    nothrow @nogc:
    MTLRenderPipelineState newRenderPipelineStateWithDescriptor(MTL4RenderPipelineDescriptor descriptor,
        void* compilerTaskOptions, NSError* error)
        @selector("newRenderPipelineStateWithDescriptor:compilerTaskOptions:error:");
    MTLComputePipelineState newComputePipelineStateWithDescriptor(MTL4ComputePipelineDescriptor descriptor,
        void* compilerTaskOptions, NSError* error)
        @selector("newComputePipelineStateWithDescriptor:compilerTaskOptions:error:");
}

extern interface MTLDevice : NSObjectProtocol
{
    nothrow @nogc:
    NSString name() @selector("name");
    bool supportsFamily(long family) @selector("supportsFamily:");
    bool supportsBCTextureCompression() @selector("supportsBCTextureCompression");
    MTL4CommandQueue newMTL4CommandQueueWithDescriptor(MTL4CommandQueueDescriptor descriptor, NSError* error)
        @selector("newMTL4CommandQueueWithDescriptor:error:");
    MTL4Compiler newCompilerWithDescriptor(MTL4CompilerDescriptor descriptor, NSError* error)
        @selector("newCompilerWithDescriptor:error:");
    MTLResidencySet newResidencySetWithDescriptor(MTLResidencySetDescriptor descriptor, NSError* error)
        @selector("newResidencySetWithDescriptor:error:");
    MTLSharedEvent newSharedEvent() @selector("newSharedEvent");
    MTL4CommandBuffer newCommandBuffer() @selector("newCommandBuffer");
    MTL4CommandAllocator newCommandAllocator() @selector("newCommandAllocator");
    MTL4ArgumentTable newArgumentTableWithDescriptor(MTL4ArgumentTableDescriptor descriptor, NSError* error)
        @selector("newArgumentTableWithDescriptor:error:");
    MTL4CounterHeap newCounterHeapWithDescriptor(MTL4CounterHeapDescriptor descriptor, NSError* error)
        @selector("newCounterHeapWithDescriptor:error:");
    MTLSizeAndAlign heapBufferSizeAndAlignWithLength(NSUInteger length, ulong options)
        @selector("heapBufferSizeAndAlignWithLength:options:");
    MTLSizeAndAlign heapTextureSizeAndAlignWithDescriptor(MTLTextureDescriptor descriptor)
        @selector("heapTextureSizeAndAlignWithDescriptor:");
    MTLHeap newHeapWithDescriptor(MTLHeapDescriptor descriptor) @selector("newHeapWithDescriptor:");
    MTLTextureViewPool newTextureViewPoolWithDescriptor(MTLResourceViewPoolDescriptor descriptor, NSError* error)
        @selector("newTextureViewPoolWithDescriptor:error:");
    MTLBuffer newBufferWithBytes(const(void)* bytes, NSUInteger length, ulong options)
        @selector("newBufferWithBytes:length:options:");
    MTLBuffer newBufferWithLength(NSUInteger length, ulong options) @selector("newBufferWithLength:options:");
    MTLSamplerState newSamplerStateWithDescriptor(MTLSamplerDescriptor descriptor)
        @selector("newSamplerStateWithDescriptor:");
    MTLLibrary newLibraryWithData(dispatch_data_t data, NSError* error) @selector("newLibraryWithData:error:");
    MTLDepthStencilState newDepthStencilStateWithDescriptor(MTLDepthStencilDescriptor descriptor)
        @selector("newDepthStencilStateWithDescriptor:");
}

// Descriptors ----------------------------------------------------------------
//
// Objective-C classes, declared as protocols (`extern interface`) and created
// with `create!T`. An `extern class` makes LDC reference the class symbol
// (`_OBJC_CLASS_$_MTL4RenderPassDescriptor`), and the dev shell links against
// Nix's Apple SDK, which predates Metal 4: half of these classes are not in it.
// Looking each class up by name at run time links against any SDK.

/// The class object of an Objective-C class: what `+new` is sent to.
extern interface ObjCClass
{
    nothrow @nogc:
    NSObjectProtocol new_() @selector("new");
}

extern interface MTLHeapDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setType(long type) @selector("setType:");
    void setSize(NSUInteger size) @selector("setSize:");
    void setStorageMode(ulong mode) @selector("setStorageMode:");
    void setHazardTrackingMode(ulong mode) @selector("setHazardTrackingMode:");
    void setResourceOptions(ulong options) @selector("setResourceOptions:");
}

extern interface MTLTextureDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setTextureType(ulong type) @selector("setTextureType:");
    void setPixelFormat(MTLPixelFormat format) @selector("setPixelFormat:");
    void setWidth(NSUInteger value) @selector("setWidth:");
    void setHeight(NSUInteger value) @selector("setHeight:");
    void setDepth(NSUInteger value) @selector("setDepth:");
    void setMipmapLevelCount(NSUInteger value) @selector("setMipmapLevelCount:");
    void setArrayLength(NSUInteger value) @selector("setArrayLength:");
    void setStorageMode(ulong mode) @selector("setStorageMode:");
    void setHazardTrackingMode(ulong mode) @selector("setHazardTrackingMode:");
    ulong usage() @selector("usage");
    void setUsage(ulong usage) @selector("setUsage:");
}

extern interface MTLTextureViewDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setPixelFormat(MTLPixelFormat format) @selector("setPixelFormat:");
    void setTextureType(ulong type) @selector("setTextureType:");
    ulong textureType() @selector("textureType");
    void setLevelRange(NSRange range) @selector("setLevelRange:");
    void setSliceRange(NSRange range) @selector("setSliceRange:");
}

extern interface MTLResourceViewPoolDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setResourceViewCount(NSUInteger count) @selector("setResourceViewCount:");
}

extern interface MTLSamplerDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setMinFilter(ulong value) @selector("setMinFilter:");
    void setMagFilter(ulong value) @selector("setMagFilter:");
    void setMipFilter(ulong value) @selector("setMipFilter:");
    void setSAddressMode(ulong value) @selector("setSAddressMode:");
    void setTAddressMode(ulong value) @selector("setTAddressMode:");
    void setRAddressMode(ulong value) @selector("setRAddressMode:");
    void setMaxAnisotropy(NSUInteger value) @selector("setMaxAnisotropy:");
    void setCompareFunction(ulong value) @selector("setCompareFunction:");
    void setSupportArgumentBuffers(bool value) @selector("setSupportArgumentBuffers:");
}

extern interface MTLStencilDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setStencilCompareFunction(ulong value) @selector("setStencilCompareFunction:");
    void setStencilFailureOperation(ulong value) @selector("setStencilFailureOperation:");
    void setDepthFailureOperation(ulong value) @selector("setDepthFailureOperation:");
    void setDepthStencilPassOperation(ulong value) @selector("setDepthStencilPassOperation:");
    void setReadMask(uint value) @selector("setReadMask:");
    void setWriteMask(uint value) @selector("setWriteMask:");
}

extern interface MTLDepthStencilDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setDepthCompareFunction(ulong value) @selector("setDepthCompareFunction:");
    void setDepthWriteEnabled(bool value) @selector("setDepthWriteEnabled:");
    void setFrontFaceStencil(MTLStencilDescriptor value) @selector("setFrontFaceStencil:");
    void setBackFaceStencil(MTLStencilDescriptor value) @selector("setBackFaceStencil:");
}

extern interface MTL4CommandQueueDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setFeedbackQueue(dispatch_queue_t queue) @selector("setFeedbackQueue:");
}

extern interface MTL4CompilerDescriptor : NSObjectProtocol
{
    nothrow @nogc:
}

extern interface MTLResidencySetDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setInitialCapacity(NSUInteger value) @selector("setInitialCapacity:");
}

extern interface MTL4ArgumentTableDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setMaxBufferBindCount(NSUInteger value) @selector("setMaxBufferBindCount:");
    void setInitializeBindings(bool value) @selector("setInitializeBindings:");
}

extern interface MTL4CounterHeapDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setType(long value) @selector("setType:");
    void setCount(NSUInteger value) @selector("setCount:");
}

extern interface MTL4FunctionDescriptor : NSObjectProtocol
{
}

extern interface MTL4LibraryFunctionDescriptor : MTL4FunctionDescriptor
{
    nothrow @nogc:
    void setLibrary(MTLLibrary library) @selector("setLibrary:");
    void setName(NSString name) @selector("setName:");
}

extern interface MTL4RenderPipelineColorAttachmentDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setPixelFormat(MTLPixelFormat value) @selector("setPixelFormat:");
    void setWriteMask(ulong value) @selector("setWriteMask:");
    void setBlendingState(long value) @selector("setBlendingState:");
    void setSourceRGBBlendFactor(ulong value) @selector("setSourceRGBBlendFactor:");
    void setDestinationRGBBlendFactor(ulong value) @selector("setDestinationRGBBlendFactor:");
    void setRgbBlendOperation(ulong value) @selector("setRgbBlendOperation:");
    void setSourceAlphaBlendFactor(ulong value) @selector("setSourceAlphaBlendFactor:");
    void setDestinationAlphaBlendFactor(ulong value) @selector("setDestinationAlphaBlendFactor:");
    void setAlphaBlendOperation(ulong value) @selector("setAlphaBlendOperation:");
}

extern interface MTL4RenderPipelineColorAttachmentDescriptorArray : NSObjectProtocol
{
    nothrow @nogc:
    MTL4RenderPipelineColorAttachmentDescriptor objectAtIndexedSubscript(NSUInteger index)
        @selector("objectAtIndexedSubscript:");
}

extern interface MTL4PipelineDescriptor : NSObjectProtocol
{
}

extern interface MTL4RenderPipelineDescriptor : MTL4PipelineDescriptor
{
    nothrow @nogc:
    void setVertexFunctionDescriptor(MTL4LibraryFunctionDescriptor value) @selector("setVertexFunctionDescriptor:");
    void setFragmentFunctionDescriptor(MTL4LibraryFunctionDescriptor value) @selector("setFragmentFunctionDescriptor:");
    void setInputPrimitiveTopology(ulong value) @selector("setInputPrimitiveTopology:");
    MTL4RenderPipelineColorAttachmentDescriptorArray colorAttachments() @selector("colorAttachments");
}

extern interface MTL4ComputePipelineDescriptor : MTL4PipelineDescriptor
{
    nothrow @nogc:
    void setComputeFunctionDescriptor(MTL4LibraryFunctionDescriptor value) @selector("setComputeFunctionDescriptor:");
    void setRequiredThreadsPerThreadgroup(MTLSize value) @selector("setRequiredThreadsPerThreadgroup:");
}

extern interface MTLRenderPassAttachmentDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    void setTexture(MTLTexture value) @selector("setTexture:");
    void setLevel(NSUInteger value) @selector("setLevel:");
    void setSlice(NSUInteger value) @selector("setSlice:");
    void setDepthPlane(NSUInteger value) @selector("setDepthPlane:");
    void setLoadAction(ulong value) @selector("setLoadAction:");
    void setStoreAction(ulong value) @selector("setStoreAction:");
}

extern interface MTLRenderPassColorAttachmentDescriptor : MTLRenderPassAttachmentDescriptor
{
    nothrow @nogc:
    void setClearColor(MTLClearColor value) @selector("setClearColor:");
}

extern interface MTLRenderPassDepthAttachmentDescriptor : MTLRenderPassAttachmentDescriptor
{
    nothrow @nogc:
    void setClearDepth(double value) @selector("setClearDepth:");
}

extern interface MTLRenderPassStencilAttachmentDescriptor : MTLRenderPassAttachmentDescriptor
{
    nothrow @nogc:
    void setClearStencil(uint value) @selector("setClearStencil:");
}

extern interface MTLRenderPassColorAttachmentDescriptorArray : NSObjectProtocol
{
    nothrow @nogc:
    MTLRenderPassColorAttachmentDescriptor objectAtIndexedSubscript(NSUInteger index)
        @selector("objectAtIndexedSubscript:");
}

extern interface MTL4RenderPassDescriptor : NSObjectProtocol
{
    nothrow @nogc:
    MTLRenderPassColorAttachmentDescriptorArray colorAttachments() @selector("colorAttachments");
    MTLRenderPassDepthAttachmentDescriptor depthAttachment() @selector("depthAttachment");
    MTLRenderPassStencilAttachmentDescriptor stencilAttachment() @selector("stencilAttachment");
    void setRenderTargetWidth(NSUInteger value) @selector("setRenderTargetWidth:");
    void setRenderTargetHeight(NSUInteger value) @selector("setRenderTargetHeight:");
}
