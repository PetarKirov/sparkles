/**
The Metal 4 backend: every P1 function of the public API, on macOS.

Ported function by function from `src/NoGraphicsAPIMetal.mm` (sebbbi/NoGraphicsAPI
at `ffd9f2ab`); each function names the line range it comes from. It
implements the same $(MREF nga, api) as $(MREF nga, vulkan, backend), with the
same signatures, so that a client builds against either unchanged. The
places where the API's contract does not map onto Metal 4 are listed in the
P4 README ("The friction list"); none of them changed `api.d`.

Left out, as in the Vulkan backend: presentation (`acquire`,
`submit_and_present`, the swapchain format and drawable extent: P6) and mesh
shading. A non-null `DeviceDesc.window` returns `unsupported`.

Every function is wrapped in an autorelease pool, as each of the original's
is in `@autoreleasepool`: Metal returns encoders and strings autoreleased.

Everything is `nothrow @nogc @system`: the backend dereferences application
pointers and mapped GPU memory by design.
*/
module nga.metal.backend;

version (OSX):

import core.atomic : atomicFetchAdd, atomicFetchSub, atomicLoad, atomicOp, atomicStore, cas, MemoryOrder;
import core.bitop : bsf;
import core.stdc.stdlib : atoi, getenv, realloc, free;
import core.stdc.string : memcmp, memset;
import core.stdc.stdio : snprintf;

import nga.api;
import nga.metal.bindings;
import nga.metal.state;

@system nothrow @nogc:

// ---------------------------------------------------------------------------
// Residency and timestamps (L322–L507)

private void addResident(T)(DeviceState* device, T object)
{
    MTLAllocation allocation = as!MTLAllocation(object);
    os_unfair_lock_lock(&device.residencyLock);
    device.residency.addAllocation(allocation);
    device.residency.commit();
    os_unfair_lock_unlock(&device.residencyLock);
}

private void removeResident(T)(DeviceState* device, T object)
{
    MTLAllocation allocation = as!MTLAllocation(object);
    os_unfair_lock_lock(&device.residencyLock);
    device.residency.removeAllocation(allocation);
    device.residency.commit();
    os_unfair_lock_unlock(&device.residencyLock);
}

private ref shared(T) atomicRef(T)(ref T value) => *cast(shared(T)*) &value;

/// The device's counter-page list head, read and swapped atomically.
private CounterPage* loadPages(DeviceState* device)
    => cast(CounterPage*) atomicLoad!(MemoryOrder.acq)(*cast(shared(size_t)*) &device.counterPages);

/// ditto
private bool swapPages(DeviceState* device, CounterPage* expected, CounterPage* desired)
    => cas(cast(shared(size_t)*) &device.counterPages, cast(size_t) expected, cast(size_t) desired);

/// `allocate_timestamps` (L340–L407): claims `timestampQueryCount` slots in
/// the device's lock-free list of 4096-entry counter heaps.
private bool allocateTimestamps(DeviceState* device, TimestampSlot* slots)
{
    uint allocated = 0;
    for (;;)
    {
        CounterPage* head = loadPages(device);
        uint published = 0;
        for (CounterPage* page = head; page; page = page.next)
        {
            ++published;
            for (uint word = 0; word < 64; ++word)
            {
                ulong occupied = atomicLoad!(MemoryOrder.raw)(atomicRef(page.occupied[word]));
                while (occupied != ~0UL)
                {
                    ulong available = ~occupied;
                    ulong claim = 0;
                    for (uint i = allocated; i < device.timestampQueryCount && available; ++i)
                    {
                        claim |= 1UL << bsf(available);
                        available &= available - 1;
                    }
                    if (!cas(&atomicRef(page.occupied[word]), occupied, occupied | claim))
                    {
                        occupied = atomicLoad!(MemoryOrder.raw)(atomicRef(page.occupied[word]));
                        continue;
                    }
                    while (claim)
                    {
                        const uint bit = bsf(claim);
                        slots[allocated++] = TimestampSlot(page.heap, page, null, word * 64 + bit);
                        claim &= claim - 1;
                    }
                    if (allocated == device.timestampQueryCount) return true;
                    break;
                }
            }
        }
        if (loadPages(device) != head) continue;
        uint pageCount = atomicLoad!(MemoryOrder.raw)(atomicRef(device.counterPageCount));
        if (pageCount == 32)
        {
            if (published != 32) continue;
            reportError("timestamp storage capacity exhausted", null);
            return false;
        }
        if (!cas(&atomicRef(device.counterPageCount), pageCount, pageCount + 1)) continue;
        if (loadPages(device) != head)
        {
            atomicFetchSub!(MemoryOrder.raw)(atomicRef(device.counterPageCount), 1u);
            continue;
        }
        NSError error;
        MTL4CounterHeapDescriptor counters = create!MTL4CounterHeapDescriptor();
        counters.setType(MTL4CounterHeapTypeTimestamp);
        counters.setCount(4096);
        CounterPage* page = make(CounterPage(device.metal.newCounterHeapWithDescriptor(counters, &error)));
        counters.release();
        if (!page.heap)
        {
            atomicFetchSub!(MemoryOrder.raw)(atomicRef(device.counterPageCount), 1u);
            reportError("timestamp storage", error);
            unmake(page);
            return false;
        }
        // Reserve native capacity before creation, and retain every successfully created page after publication races.
        for (;;)
        {
            page.next = head;
            if (swapPages(device, head, page)) break;
            head = loadPages(device);
        }
    }
}

/// `destroy_context` (L409–L432).
private void destroyContext(DeviceState* device, CommandBufferState* commands)
{
    for (NativeCommandBuffer* native = commands.nativeBuffers; native;)
    {
        NativeCommandBuffer* next = native.next;
        if (native.buffer) native.buffer.release();
        if (native.allocator) native.allocator.release();
        unmake(native);
        native = next;
    }
    if (commands.arguments) commands.arguments.release();
    if (commands.pass) commands.pass.release();
    for (uint i = 0; i < device.timestampQueryCount && commands.timestamps && commands.timestamps[i].page;)
    {
        CounterPage* page = commands.timestamps[i].page;
        const uint word = commands.timestamps[i].index / 64;
        ulong release = 0;
        do
            release |= 1UL << (commands.timestamps[i++].index % 64);
        while (i < device.timestampQueryCount && commands.timestamps[i].page == page && commands.timestamps[i].index / 64 == word);
        atomicOp!"&="(atomicRef(page.occupied[word]), ~release);
    }
    unmake(commands.timestamps);
    unmake(commands);
}

/// `create_context` (L434–L463).
private CommandBufferState* createContext(CommandPoolState* pool)
{
    DeviceState* device = pool.device;
    CommandBufferState* result = make(CommandBufferState(device, pool));
    NSError error;
    result.nativeBuffers = make(NativeCommandBuffer(device.metal.newCommandBuffer(), device.metal.newCommandAllocator()));
    result.commands = result.nativeBuffers.buffer;
    MTL4ArgumentTableDescriptor arguments = create!MTL4ArgumentTableDescriptor();
    arguments.setMaxBufferBindCount(3);
    arguments.setInitializeBindings(true);
    result.arguments = device.metal.newArgumentTableWithDescriptor(arguments, &error);
    arguments.release();
    if (!result.commands || !result.nativeBuffers.allocator || !result.arguments)
    {
        reportError("command context", error);
        destroyContext(device, result);
        return null;
    }
    result.pass = create!MTL4RenderPassDescriptor();
    if (device.timestampQueryCount)
    {
        result.timestamps = makeArray!TimestampSlot(device.timestampQueryCount);
        if (!allocateTimestamps(device, result.timestamps))
        {
            destroyContext(device, result);
            return null;
        }
    }
    return result;
}

/// `end_compute` (L467–L475).
private void endCompute(CommandBufferState* commands)
{
    if (commands.compute)
    {
        commands.compute.endEncoding();
        commands.compute.release();
        commands.compute = null;
    }
}

/// `native_commands` (L477–L490): the current native command buffer, opening
/// the next one after a render continuation ended the previous.
private MTL4CommandBuffer nativeCommands(CommandBufferState* commands)
{
    if (!commands.commands)
    {
        if (!commands.native.next)
            commands.native.next = make(NativeCommandBuffer(commands.device.metal.newCommandBuffer(),
                commands.device.metal.newCommandAllocator()));
        commands.native = commands.native.next;
        commands.commands = commands.native.buffer;
        ++commands.nativeCount;
        commands.commands.beginCommandBufferWithAllocator(commands.native.allocator);
    }
    return commands.commands;
}

/// `compute_encoder` (L492–L502): the open compute encoder, or a new one.
private MTL4ComputeCommandEncoder computeEncoder(CommandBufferState* commands)
{
    assert(commands.recording && !commands.render);
    if (!commands.compute)
    {
        commands.compute = as!MTL4ComputeCommandEncoder(nativeCommands(commands).computeCommandEncoder().retain());
        commands.compute.setArgumentTable(commands.arguments);
        if (commands.pso && commands.pso.compute) commands.compute.setComputePipelineState(cast() commands.pso.compute);
    }
    return commands.compute;
}

private MTLBuffer resolveBuffer(DeviceState* device, GpuRange range, out ulong offset)
    => as!MTLBuffer(cast(void*) device.bufferMap.resolve(range, offset));

// ---------------------------------------------------------------------------
// Device (L153–L759)

/// `set_error_callback` (L153–L156).
void setErrorCallback(ErrorCallback callback)
{
    errorCallback = callback;
}

/// P9: marks `device` lost. Sticky.
private void markLost(DeviceState* device) => atomicStore(device.lost, true);

/// P9: whether `device` is lost: sticky once a commit's feedback carried an
/// error, or once a loss was injected.
bool deviceLost(const(Device)* device) => atomicLoad(st(device).lost);

private shared ulong deviceGenerations; // P9, as in the Vulkan backend

/// P9: this device's number among every device made in the process, from 1.
ulong deviceGeneration(const(Device)* device) => st(device).generation;

/**
P9, debug hook, as P6's: the `submitNumber`-th submission from now (1 = the
next one) is reported `deviceLost` instead of reaching the queue; with
`afterSubmit` it is committed and the device is lost after it. Work already
committed still runs, so `waitIdle` drains it.
*/
void injectDeviceLoss(Device* device, ulong submitNumber = 1, bool afterSubmit = false)
{
    auto d = st(device);
    d.injectLossAtSubmit = submitNumber == 0 ? 0 : d.submits + submitNumber;
    d.injectLossAfterSubmit = afterSubmit;
}

/// P9, debug hook: `device` is lost from now on.
void injectDeviceLossNow(Device* device) => markLost(st(device));

/// P9: a commit ended. Metal calls it on the queue's serial dispatch queue.
private extern (C) void onFeedback(FeedbackBlock* block, MTL4CommitFeedback feedback)
{
    if (NSError error = feedback.error)
    {
        reportError("commit feedback", error);
        markLost(block.queue.device);
    }
    atomicFetchAdd(block.queue.feedbacks, 1);
}

private immutable BlockDescriptor feedbackDescriptor = BlockDescriptor(0, FeedbackBlock.sizeof);

/// `create_device` (L510–L621). Headless only: P9's presenter attaches windows.
DeviceInit createDevice(in DeviceDesc desc = DeviceDesc.init)
{
    if (desc.swapchainColorSpace != ColorSpace.srgb)
    {
        reportError("unsupported swapchain color space", null);
        return DeviceInit(null, GpuError.unsupported);
    }
    if (desc.window)
    {
        reportError("presentation is not part of P4 (a CAMetalLayer window)", null);
        return DeviceInit(null, GpuError.unsupported);
    }
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = make!DeviceState();
    // MetalTools on macOS 26.6.2 cannot enumerate placed resources through heap residency.
    const(char)* shaderValidation = getenv("MTL_SHADER_VALIDATION");
    device.shaderValidation = shaderValidation && atoi(shaderValidation) != 0;
    device.metal = MTLCreateSystemDefaultDevice();
    if (!device.metal || !device.metal.supportsFamily(MTLGPUFamilyApple7) || !device.metal.supportsFamily(MTLGPUFamilyMetal4))
    {
        reportError("Apple7 and Metal4 GPU support is required", null);
        destroyDevice(cast(Device*) device);
        return DeviceInit(null, GpuError.unsupported);
    }
    NSError error;
    assert(desc.desiredQueueCount, "create_device requires at least one queue");
    device.caps.generalQueueCount = desc.desiredQueueCount;
    device.caps.computeQueueCount = desc.desiredComputeQueueCount;
    device.caps.copyQueueCount = desc.desiredCopyQueueCount;
    device.caps.queueCount = desc.desiredQueueCount + desc.desiredComputeQueueCount + desc.desiredCopyQueueCount;
    device.queues = makeArray!Queue(device.caps.queueCount);
    device.generation = atomicFetchAdd(deviceGenerations, 1) + 1;
    foreach (i; 0 .. device.caps.queueCount)
    {
        Queue* queue = &device.queues[i];
        queue.kind = i < desc.desiredQueueCount ? QueueKind.general
            : i < desc.desiredQueueCount + desc.desiredComputeQueueCount ? QueueKind.compute : QueueKind.copy;
        queue.feedback = dispatch_queue_create("NoGraphicsAPI Metal feedback",
            dispatch_queue_attr_make_with_autorelease_frequency(null, dispatchAutoreleaseFrequencyWorkItem));
        MTL4CommandQueueDescriptor descriptor = create!MTL4CommandQueueDescriptor();
        descriptor.setFeedbackQueue(queue.feedback);
        queue.queue = device.metal.newMTL4CommandQueueWithDescriptor(descriptor, &error);
        // This SDK's destructor releases its assign-only feedbackQueue; retain ownership in Queue.
        descriptor.setFeedbackQueue(null);
        descriptor.release();
        queue.completion = device.metal.newSharedEvent();
        queue.device = device;
        queue.feedbackBlock = FeedbackBlock(_NSConcreteGlobalBlock.ptr, 1 << 28, 0, &onFeedback, &feedbackDescriptor, queue);
        queue.options = create!MTL4CommitOptions();
        if (!queue.queue || !queue.completion)
        {
            reportError("command queue", error);
            destroyDevice(cast(Device*) device);
            return DeviceInit(null, GpuError.driverError);
        }
    }
    MTL4CompilerDescriptor compiler = create!MTL4CompilerDescriptor();
    device.compiler = device.metal.newCompilerWithDescriptor(compiler, &error);
    compiler.release();
    if (!device.compiler)
    {
        reportError("pipeline compiler", error);
        destroyDevice(cast(Device*) device);
        return DeviceInit(null, GpuError.driverError);
    }
    MTLResidencySetDescriptor residency = create!MTLResidencySetDescriptor();
    residency.setInitialCapacity(256);
    device.residency = device.metal.newResidencySetWithDescriptor(residency, &error);
    residency.release();
    if (!device.residency)
    {
        reportError("residency set", error);
        destroyDevice(cast(Device*) device);
        return DeviceInit(null, GpuError.driverError);
    }
    foreach (i; 0 .. device.caps.queueCount)
        device.queues[i].queue.addResidencySet(device.residency);
    device.timestampQueryCount = desc.timestampQueryCount;
    snprintf(device.name.ptr, device.name.length, "%s", device.metal.name.UTF8String);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    device.caps = DeviceCaps(
        deviceName: device.name.ptr,
        queueCount: device.caps.queueCount,
        generalQueueCount: desc.desiredQueueCount,
        computeQueueCount: desc.desiredComputeQueueCount,
        copyQueueCount: desc.desiredCopyQueueCount,
        maxPushDataSize: 256,
        textureHeapAlignment: 16_384,
        timestampPeriodNs: cast(float) timebase.numer / cast(float) timebase.denom,
        subTexelPrecisionBits: 8,
        textureCompressionBc: device.metal.supportsBCTextureCompression,
        textureCompressionAstc: true,
        storageInputOutput16: true,
        indirectMeshDraw: device.metal.supportsFamily(MTLGPUFamilyApple9),
    );
    return DeviceInit(cast(Device*) device);
}

/// `destroy_device` (L623–L657).
void destroyDevice(Device* handle)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    if (!device) return;
    foreach (i; 0 .. device.caps.queueCount)
    {
        Queue* queue = &device.queues[i];
        assert(!queue.completion || queue.completion.signaledValue >= queue.submittedValue);
        if (device.residency && queue.queue) queue.queue.removeResidencySet(device.residency);
        if (queue.options) queue.options.release();
        if (queue.completion) queue.completion.release();
        if (queue.queue) queue.queue.release();
        if (queue.feedback) dispatch_release(queue.feedback);
        free(queue.submission);
    }
    unmake(device.queues);
    for (CounterPage* page = device.counterPages; page;)
    {
        CounterPage* next = page.next;
        foreach (word; 0 .. 64)
            assert(!atomicLoad!(MemoryOrder.raw)(atomicRef(page.occupied[word])), "a command pool outlives its device");
        page.heap.release();
        unmake(page);
        page = next;
    }
    if (device.residency) device.residency.release();
    if (device.compiler) device.compiler.release();
    if (device.metal) device.metal.release();
    unmake(device);
}

/// `get_device_caps` (L659).
ref const(DeviceCaps) getDeviceCaps(const(Device)* device) => st(device).caps;

/// P4a: the Metal backend never emulates descriptor heaps; the tests and
/// probes shared with the Vulkan backend ask both.
bool usesHeapEmulation(const(Device)* device) => false;

/// `supports_texture_format` (L661–L679).
bool supportsTextureFormat(const(Device)* device, Format format, TextureUsage usage)
{
    if (pixelFormat(format) == MTLPixelFormat.invalid || format == Format.d24UnormS8Uint) return false;
    const TextureFormatInfo info = getTextureFormatInfo(format);
    if (info.depth && info.stencil
        && (hasUsage(usage, TextureUsage.transferSource) || hasUsage(usage, TextureUsage.transferDestination))) return false;
    const bool compressed = info.blockExtent.x > 1;
    const bool bc = format >= Format.bc3Srgb && format <= Format.bc7Unorm;
    if (bc && !st(device).caps.textureCompressionBc) return false;
    if (hasUsage(usage, TextureUsage.storage))
    {
        with (Format)
            if (compressed || info.depth || info.stencil || format == r8Srgb || format == rg8Srgb
                || format == rgba8Srgb || format == bgra8Srgb || format == rgba4Unorm
                || format == r5g5b5a1Unorm || format == r5g6b5Unorm) return false;
    }
    if (hasUsage(usage, TextureUsage.colorAttachment) && (compressed || info.depth || info.stencil)) return false;
    if (hasUsage(usage, TextureUsage.depthStencilAttachment) && !(info.depth || info.stencil)) return false;
    return true;
}

/// `create_timeline_semaphore` (L706–L715).
TimelineSemaphore* createTimelineSemaphore(Device* device, ulong initialValue = 0)
{
    auto autorelease = AutoreleasePool.push();
    auto result = make(TimelineSemaphoreState(st(device), st(device).metal.newSharedEvent()));
    if (!result.event)
    {
        reportError("timeline", null);
        unmake(result);
        return null;
    }
    result.event.setSignaledValue(initialValue);
    return cast(TimelineSemaphore*) result;
}

/// `destroy_timeline_semaphore` (L717–L725).
void destroyTimelineSemaphore(TimelineSemaphore* semaphore)
{
    auto autorelease = AutoreleasePool.push();
    if (!semaphore) return;
    st(semaphore).event.release();
    unmake(st(semaphore));
}

/// `timeline_completed_value` (L727–L733).
ulong timelineCompletedValue(const(TimelineSemaphore)* semaphore)
{
    auto autorelease = AutoreleasePool.push();
    return (cast() st(semaphore).event).signaledValue;
}

/**
`wait_timeline` (L735–L742). P9: with a timeout, and loss as a value, as P6 made
the Vulkan backend's. Waits in steps of 100 ms at most, so that a loss another
thread observes ends the wait.
*/
GpuError waitTimeline(TimelinePoint point, ulong timeoutNs = ulong.max)
{
    auto autorelease = AutoreleasePool.push();
    assert(point.semaphore, "wait_timeline requires a live timeline semaphore");
    auto semaphore = st(point.semaphore);
    ulong leftMs = timeoutNs == ulong.max ? ulong.max : (timeoutNs + 999_999) / 1_000_000;
    for (;;)
    {
        if (atomicLoad(semaphore.device.lost)) return GpuError.deviceLost;
        const step = leftMs < 100 ? leftMs : 100;
        if (semaphore.event.waitUntilSignaledValue(point.value, step))
            return atomicLoad(semaphore.device.lost) ? GpuError.deviceLost : GpuError.none;
        if (leftMs != ulong.max) leftMs -= step;
        if (!leftMs) return GpuError.timeout;
    }
}

/// P9: `timeline_completed_value` with loss as a value.
GpuError queryTimeline(const(TimelineSemaphore)* semaphore, out ulong value)
{
    if (atomicLoad(st(semaphore).device.lost)) return GpuError.deviceLost;
    value = timelineCompletedValue(semaphore);
    return GpuError.none;
}

/**
`wait_idle` (L744–L759). P9: on a lost device it still drains, and then returns
`deviceLost`. The drain is RHB17's: every queue's completion event reaches a
value signalled after the last operation, and every commit's feedback has run.
*/
GpuError waitIdle(Device* handle)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    foreach (i; 0 .. device.caps.queueCount)
        device.queues[i].queue.signalEvent(device.queues[i].completion, ++device.queues[i].submittedValue);
    foreach (i; 0 .. device.caps.queueCount)
    {
        Queue* queue = &device.queues[i];
        while (!queue.completion.waitUntilSignaledValue(queue.submittedValue, 1000)) {}
        // The feedback is delivered after the event, on the queue's dispatch queue.
        while (atomicLoad(queue.feedbacks) < atomicLoad(queue.commits)) usleep(50);
    }
    if (!atomicLoad(device.lost)) return GpuError.none;
    atomicStore(device.drained, true);
    return GpuError.deviceLost;
}

/// P9: whether a `waitIdle` on the lost `device` proved that it runs nothing more.
bool deviceDrained(const(Device)* device) => atomicLoad(st(device).drained);

// ---------------------------------------------------------------------------
// Memory and textures (L761–L900)

/// `create_gpu_heap` (L761–L790): a placement heap holding one buffer whose
/// GPU address is the heap's.
GpuHeap createGpuHeap(Device* handle, ulong byteCount, MemoryType memory = MemoryType.cpuVisible)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    ulong options = memory == MemoryType.gpuOnly ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared;
    if (memory == MemoryType.cpuVisible) options |= MTLResourceCPUCacheModeWriteCombined;
    options |= MTLResourceHazardTrackingModeUntracked;
    const MTLSizeAndAlign requirements = device.metal.heapBufferSizeAndAlignWithLength(byteCount, options);
    if (!requirements.size || !requirements.align_)
    {
        reportError("GPU heap memory requirements", null);
        return GpuHeap.init;
    }
    MTLHeapDescriptor desc = create!MTLHeapDescriptor();
    desc.setType(MTLHeapTypePlacement);
    desc.setSize(alignUp(requirements.size, requirements.align_));
    desc.setResourceOptions(options);
    auto owner = make(GpuHeapOwnerState(device, device.metal.newHeapWithDescriptor(desc)));
    desc.release();
    owner.buffer = owner.heap ? owner.heap.newBufferWithLength(byteCount, options, 0) : null;
    if (!owner.buffer)
    {
        reportError("GPU heap", null);
        if (owner.heap) owner.heap.release();
        unmake(owner);
        return GpuHeap.init;
    }
    owner.record = device.bufferMap.insert(owner.buffer.gpuAddress, byteCount, cast(ulong) cast(void*) owner.buffer);
    addResident(device, device.shaderValidation ? as!MTLAllocation(owner.buffer) : as!MTLAllocation(owner.heap));
    return GpuHeap(GpuCpuRange!ubyte(
        memory == MemoryType.gpuOnly ? null : cast(ubyte*) owner.buffer.contents,
        cast(ubyte*) owner.buffer.gpuAddress, byteCount), cast(const(GpuHeapOwner)*) owner);
}

/// `destroy_gpu_heap` (L792–L804).
void destroyGpuHeap(in GpuHeap heap)
{
    auto autorelease = AutoreleasePool.push();
    if (!heap.owner) return;
    GpuHeapOwnerState* owner = cast(GpuHeapOwnerState*) heap.owner;
    owner.device.bufferMap.remove(owner.record);
    removeResident(owner.device, owner.device.shaderValidation ? as!MTLAllocation(owner.buffer) : as!MTLAllocation(owner.heap));
    owner.buffer.release();
    owner.heap.release();
    unmake(owner);
}

/// `create_texture_heap` (L806–L821).
TextureHeap createTextureHeap(Device* handle, ulong byteCount)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    MTLHeapDescriptor desc = create!MTLHeapDescriptor();
    desc.setType(MTLHeapTypePlacement);
    desc.setSize(byteCount);
    desc.setStorageMode(MTLStorageModePrivate);
    desc.setHazardTrackingMode(MTLHazardTrackingModeUntracked);
    auto owner = make(TextureHeapOwnerState(device, device.metal.newHeapWithDescriptor(desc)));
    desc.release();
    if (!owner.heap)
    {
        reportError("texture heap", null);
        unmake(owner);
        return TextureHeap.init;
    }
    if (!device.shaderValidation) addResident(device, owner.heap);
    return TextureHeap(byteCount, cast(const(TextureHeapOwner)*) owner);
}

/// `destroy_texture_heap` (L823–L832).
void destroyTextureHeap(in TextureHeap heap)
{
    auto autorelease = AutoreleasePool.push();
    if (!heap.owner) return;
    auto owner = cast(TextureHeapOwnerState*) heap.owner;
    if (!owner.device.shaderValidation) removeResident(owner.device, owner.heap);
    owner.heap.release();
    unmake(owner);
}

/// `get_texture_size_align` (L834–L850).
SizeAlign getTextureSizeAlign(Device* handle, in TextureDesc desc)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    if (!supportsTextureFormat(handle, desc.format, desc.usage))
    {
        reportError("unsupported texture format or usage", null);
        return SizeAlign.init;
    }
    MTLTextureDescriptor descriptor = textureDescriptor(desc);
    const MTLSizeAndAlign result = device.metal.heapTextureSizeAndAlignWithDescriptor(descriptor);
    descriptor.release();
    if (!result.size || !result.align_)
    {
        reportError("texture memory requirements", null);
        return SizeAlign.init;
    }
    assert(device.caps.textureHeapAlignment % result.align_ == 0);
    return SizeAlign(result.size, result.align_);
}

/// `create_texture` (L852–L864): placed at `offset` in `heap`; records no GPU commands.
Texture* createTexture(Device* handle, in TextureDesc desc, in TextureHeap heap, ulong offset)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    auto heapOwner = cast(TextureHeapOwnerState*) heap.owner;
    assert(device && heapOwner && heapOwner.device == device);
    MTLTextureDescriptor descriptor = textureDescriptor(desc);
    MTLTexture texture = heapOwner.heap.newTextureWithDescriptor(descriptor, offset);
    descriptor.release();
    if (!texture)
    {
        reportError("texture", null);
        return null;
    }
    if (device.shaderValidation) addResident(device, texture);
    return cast(Texture*) make(TextureState(device, texture, desc));
}

/// `destroy_texture` (L866–L875).
void destroyTexture(Texture* handle)
{
    auto autorelease = AutoreleasePool.push();
    TextureState* texture = st(handle);
    if (!texture) return;
    if (texture.device.shaderValidation) removeResident(texture.device, texture.texture);
    texture.texture.release();
    unmake(texture);
}

/// `initialize_texture` (L877–L882): a no-op on Metal; the contract still applies.
void initializeTexture(CommandBuffer* commands, Texture* texture)
{
    assert(commands && texture && st(commands).device == st(texture).device && st(commands).recording && !st(commands).render);
}

/// `create_render_view` (L884–L890).
RenderView* createRenderView(Texture* texture, in RenderViewDesc desc = RenderViewDesc.init)
{
    auto autorelease = AutoreleasePool.push();
    st(texture).texture.retain();
    return cast(RenderView*) make(RenderViewState(st(texture).texture, desc.mipLevel, desc.slice));
}

/// `destroy_render_view` (L892–L900).
void destroyRenderView(RenderView* handle)
{
    auto autorelease = AutoreleasePool.push();
    if (!handle) return;
    st(handle).texture.release();
    unmake(st(handle));
}

// ---------------------------------------------------------------------------
// Descriptor heaps (L902–L1048)

/// `create_texture_descriptor_heap` (L902–L919): an `MTLTextureViewPool`,
/// whose base resource ID a shader adds its index to; the ID lives in a
/// one-word buffer bound at argument-table slot 1.
TextureDescriptorHeap* createTextureDescriptorHeap(Device* handle, uint capacity)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    NSError error;
    MTLResourceViewPoolDescriptor desc = create!MTLResourceViewPoolDescriptor();
    desc.setResourceViewCount(capacity);
    auto result = make(TextureDescriptorHeapState(device));
    result.capacity = capacity;
    result.pool = device.metal.newTextureViewPoolWithDescriptor(desc, &error);
    desc.release();
    if (!result.pool)
    {
        reportError("texture descriptor heap", error);
        unmake(result);
        return null;
    }
    const MTLResourceID base = result.pool.baseResourceID;
    result.base = device.metal.newBufferWithBytes(&base, base.sizeof, MTLResourceStorageModeShared);
    if (!result.base)
    {
        reportError("texture pool base", null);
        result.pool.release();
        unmake(result);
        return null;
    }
    addResident(device, result.base);
    return cast(TextureDescriptorHeap*) result;
}

/// `destroy_texture_descriptor_heap` (L921–L931).
void destroyTextureDescriptorHeap(TextureDescriptorHeap* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto heap = st(handle);
    if (!heap) return;
    removeResident(heap.device, heap.base);
    heap.base.release();
    heap.pool.release();
    unmake(heap);
}

/// `write_texture_descriptor` (L933–L953).
void writeTextureDescriptor(TextureDescriptorHeap* handle, uint index, const(Texture)* textureHandle,
    TextureDescriptorType type, in TextureDescriptorDesc desc = TextureDescriptorDesc.init)
{
    auto autorelease = AutoreleasePool.push();
    auto heap = st(handle);
    auto texture = cast(TextureState*) st(textureHandle);
    assert(index < heap.capacity && texture.device == heap.device);
    MTLTextureViewDescriptor view = create!MTLTextureViewDescriptor();
    view.setPixelFormat(pixelFormat(desc.format == Format.undefined ? texture.desc.format : desc.format));
    if (desc.aspect == TextureAspect.stencil && texture.desc.format == Format.d32FloatS8Uint)
        view.setPixelFormat(MTLPixelFormat.x32Stencil8);
    view.setTextureType(texture.texture.textureType);
    if (type == TextureDescriptorType.storage
        && (view.textureType == MTLTextureTypeCube || view.textureType == MTLTextureTypeCubeArray))
        view.setTextureType(MTLTextureType2DArray);
    view.setLevelRange(NSRange(desc.baseMip, desc.mipCount ? desc.mipCount : texture.desc.mipLevels - desc.baseMip));
    view.setSliceRange(NSRange(desc.baseLayer, desc.layerCount ? desc.layerCount : texture.desc.layerCount - desc.baseLayer));
    const MTLResourceID resource = heap.pool.setTextureView(texture.texture, view, index);
    assert(resource._impl == heap.pool.baseResourceID._impl + index, "MTLTextureViewPool resource IDs must be contiguous");
    view.release();
}

/// `copy_texture_descriptors` (L955–L976).
void copyTextureDescriptors(const(TextureDescriptorHeap)* sourceHandle, uint sourceIndex,
    TextureDescriptorHeap* destinationHandle, uint destinationIndex, uint count)
{
    auto autorelease = AutoreleasePool.push();
    auto source = cast(TextureDescriptorHeapState*) st(sourceHandle);
    auto destination = st(destinationHandle);
    assert(source.device == destination.device && sourceIndex + count <= source.capacity
        && destinationIndex + count <= destination.capacity);
    if (!count || (source == destination && sourceIndex == destinationIndex)) return;
    if (source == destination && destinationIndex > sourceIndex && destinationIndex < sourceIndex + count)
    {
        for (uint i = count; i != 0; --i)
            destination.pool.copyResourceViewsFromPool(source.pool, NSRange(sourceIndex + i - 1, 1), destinationIndex + i - 1);
    }
    else if (source == destination && sourceIndex > destinationIndex && sourceIndex < destinationIndex + count)
    {
        for (uint i = 0; i < count; ++i)
            destination.pool.copyResourceViewsFromPool(source.pool, NSRange(sourceIndex + i, 1), destinationIndex + i);
    }
    else
        destination.pool.copyResourceViewsFromPool(source.pool, NSRange(sourceIndex, count), destinationIndex);
}

/// `create_sampler_descriptor_heap` (L978–L990): an array of 8-byte
/// sampler resource IDs, bound at argument-table slot 2.
SamplerDescriptorHeap* createSamplerDescriptorHeap(Device* handle, uint capacity)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    auto result = make(SamplerDescriptorHeapState(device));
    result.capacity = capacity;
    result.buffer = device.metal.newBufferWithLength(capacity * MTLResourceID.sizeof, MTLResourceStorageModeShared);
    if (!result.buffer)
    {
        reportError("sampler heap", null);
        unmake(result);
        return null;
    }
    result.samplers = makeArray!MTLSamplerState(capacity);
    memset(result.buffer.contents, 0, capacity * MTLResourceID.sizeof);
    addResident(device, result.buffer);
    return cast(SamplerDescriptorHeap*) result;
}

/// `destroy_sampler_descriptor_heap` (L992–L1003).
void destroySamplerDescriptorHeap(SamplerDescriptorHeap* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto heap = st(handle);
    if (!heap) return;
    foreach (i; 0 .. heap.capacity)
        if (heap.samplers[i]) heap.samplers[i].release();
    unmake(heap.samplers);
    removeResident(heap.device, heap.buffer);
    heap.buffer.release();
    unmake(heap);
}

/// `write_sampler_descriptor` (L1005–L1028).
void writeSamplerDescriptor(SamplerDescriptorHeap* handle, uint index, in SamplerDesc desc = SamplerDesc.init)
{
    auto autorelease = AutoreleasePool.push();
    auto heap = st(handle);
    assert(index < heap.capacity);
    static immutable ulong[3] addressModes = [MTLSamplerAddressModeRepeat, MTLSamplerAddressModeMirrorRepeat,
        MTLSamplerAddressModeClampToEdge];
    MTLSamplerDescriptor sampler = create!MTLSamplerDescriptor();
    sampler.setMinFilter(desc.minFilter == Filter.linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest);
    sampler.setMagFilter(desc.magFilter == Filter.linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest);
    sampler.setMipFilter(desc.mipFilter == Filter.linear ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest);
    sampler.setSAddressMode(addressModes[desc.addressU]);
    sampler.setTAddressMode(addressModes[desc.addressV]);
    sampler.setRAddressMode(addressModes[desc.addressW]);
    sampler.setMaxAnisotropy(desc.anisotropic ? 4 : 1);
    sampler.setCompareFunction(desc.compareEnabled ? cast(ulong) desc.compare : MTLCompareFunctionNever);
    sampler.setSupportArgumentBuffers(true);
    MTLSamplerState state = heap.device.metal.newSamplerStateWithDescriptor(sampler);
    sampler.release();
    assert(state);
    if (heap.samplers[index]) heap.samplers[index].release();
    heap.samplers[index] = state;
    (cast(MTLResourceID*) heap.buffer.contents)[index] = state.gpuResourceID;
}

/// `copy_sampler_descriptors` (L1030–L1048).
void copySamplerDescriptors(const(SamplerDescriptorHeap)* sourceHandle, uint sourceIndex,
    SamplerDescriptorHeap* destinationHandle, uint destinationIndex, uint count)
{
    auto autorelease = AutoreleasePool.push();
    auto source = cast(SamplerDescriptorHeapState*) st(sourceHandle);
    auto destination = st(destinationHandle);
    assert(source.device == destination.device && sourceIndex + count <= source.capacity
        && destinationIndex + count <= destination.capacity);
    if (!count || (source == destination && sourceIndex == destinationIndex)) return;
    const bool backwards = source == destination && destinationIndex > sourceIndex;
    foreach (n; 0 .. count)
    {
        const uint i = backwards ? count - 1 - n : n;
        MTLSamplerState state = source.samplers[sourceIndex + i];
        if (state) state.retain();
        if (destination.samplers[destinationIndex + i]) destination.samplers[destinationIndex + i].release();
        destination.samplers[destinationIndex + i] = state;
        (cast(MTLResourceID*) destination.buffer.contents)[destinationIndex + i] = state ? state.gpuResourceID : MTLResourceID.init;
    }
}

// ---------------------------------------------------------------------------
// Pipelines (L1050–L1186)

/// `shader_function` (L1052–L1067): a +1 function descriptor for a metallib
/// entry point, or null for an omitted stage.
private MTL4LibraryFunctionDescriptor shaderFunction(DeviceState* device, ref const ShaderStage stage)
{
    if (!stage.code.length) return null;
    assert(stage.code.ptr && stage.code.length >= 4, "PSO stage requires a metallib signature");
    assert(memcmp(stage.code.ptr, "MTLB".ptr, 4) == 0, "PSO stage does not contain a metallib binary");
    NSError error;
    dispatch_data_t data = dispatch_data_create(stage.code.ptr, stage.code.length, null, null);
    MTLLibrary library = device.metal.newLibraryWithData(data, &error);
    dispatch_release(data);
    if (!library)
    {
        reportError("shader library", error);
        return null;
    }
    MTL4LibraryFunctionDescriptor function_ = create!MTL4LibraryFunctionDescriptor();
    function_.setLibrary(library);
    function_.setName(NSString.stringWithUTF8String(stage.entryPoint));
    library.release();
    return function_;
}

/// `blend_factor` (L1069–L1078).
private ulong blendFactor(BlendFactor factor)
{
    static immutable ulong[11] factors = [
        MTLBlendFactorZero, MTLBlendFactorOne, MTLBlendFactorSourceColor, MTLBlendFactorOneMinusSourceColor,
        MTLBlendFactorDestinationColor, MTLBlendFactorOneMinusDestinationColor, MTLBlendFactorSourceAlpha,
        MTLBlendFactorOneMinusSourceAlpha, MTLBlendFactorDestinationAlpha, MTLBlendFactorOneMinusDestinationAlpha,
        MTLBlendFactorSourceAlphaSaturated,
    ];
    return factors[factor];
}

/// `color_targets` (L1080–L1096).
private void colorTargets(MTL4RenderPipelineColorAttachmentDescriptorArray attachments, const(ColorTargetDesc)[] targets)
{
    foreach (i, ref target; targets)
    {
        auto attachment = attachments.objectAtIndexedSubscript(i);
        attachment.setPixelFormat(pixelFormat(target.format));
        attachment.setWriteMask(((target.writeMask & 1) << 3) | ((target.writeMask & 2) << 1)
            | ((target.writeMask & 4) >> 1) | ((target.writeMask & 8) >> 3));
        attachment.setBlendingState(target.blend.enabled ? MTL4BlendStateEnabled : MTL4BlendStateDisabled);
        attachment.setSourceRGBBlendFactor(blendFactor(target.blend.color.source));
        attachment.setDestinationRGBBlendFactor(blendFactor(target.blend.color.destination));
        attachment.setRgbBlendOperation(target.blend.color.operation);
        attachment.setSourceAlphaBlendFactor(blendFactor(target.blend.alpha.source));
        attachment.setDestinationAlphaBlendFactor(blendFactor(target.blend.alpha.destination));
        attachment.setAlphaBlendOperation(target.blend.alpha.operation);
    }
}

/// `create_graphics_pso` (L1099–L1124). Triangle lists only, as the API has no topology.
PSO* createGraphicsPso(Device* handle, in GraphicsPSODesc desc)
{
    assert(desc.vertex.code.length, "Graphics PSOs require a vertex stage");
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    MTL4RenderPipelineDescriptor pipeline = create!MTL4RenderPipelineDescriptor();
    MTL4LibraryFunctionDescriptor vertex = shaderFunction(device, desc.vertex);
    MTL4LibraryFunctionDescriptor fragment = shaderFunction(device, desc.fragment);
    if (!vertex || (desc.fragment.code.length && !fragment))
    {
        if (vertex) vertex.release();
        if (fragment) fragment.release();
        pipeline.release();
        return null;
    }
    pipeline.setVertexFunctionDescriptor(vertex);
    pipeline.setFragmentFunctionDescriptor(fragment);
    pipeline.setInputPrimitiveTopology(MTLPrimitiveTopologyClassTriangle);
    colorTargets(pipeline.colorAttachments, desc.colorTargets);
    NSError error;
    MTLRenderPipelineState state = device.compiler.newRenderPipelineStateWithDescriptor(pipeline, null, &error);
    vertex.release();
    if (fragment) fragment.release();
    pipeline.release();
    if (!state)
    {
        reportError("graphics pipeline", error);
        return null;
    }
    addResident(device, state);
    auto pso = make(PSOState(device, state, null, desc.rasterization));
    return cast(PSO*) pso;
}

/// `create_compute_pso` (L1155–L1173). `compute.threadgroupSize` must match
/// the shader's `numthreads`: Metal takes it from the pipeline, not the code.
PSO* createComputePso(Device* handle, in ShaderStage compute)
{
    assert(compute.code.length, "Compute PSOs require a compute stage");
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    MTL4LibraryFunctionDescriptor function_ = shaderFunction(device, compute);
    if (!function_) return null;
    MTL4ComputePipelineDescriptor desc = create!MTL4ComputePipelineDescriptor();
    desc.setComputeFunctionDescriptor(function_);
    desc.setRequiredThreadsPerThreadgroup(metalSize(compute.threadgroupSize));
    NSError error;
    MTLComputePipelineState state = device.compiler.newComputePipelineStateWithDescriptor(desc, null, &error);
    function_.release();
    desc.release();
    if (!state)
    {
        reportError("compute pipeline", error);
        return null;
    }
    addResident(device, state);
    auto pso = make(PSOState(device, null, state));
    pso.threads = metalSize(compute.threadgroupSize);
    return cast(PSO*) pso;
}

/// `destroy_pso` (L1175–L1186).
void destroyPso(PSO* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto pso = st(handle);
    if (!pso) return;
    if (pso.render) removeResident(pso.device, pso.render);
    if (pso.compute) removeResident(pso.device, pso.compute);
    if (pso.render) pso.render.release();
    if (pso.compute) pso.compute.release();
    unmake(pso);
}

// ---------------------------------------------------------------------------
// Command pools, buffers and submission (L1188–L1333)

/// `create_command_pool` (L1188–L1210): pre-creates the 17 common depth states.
CommandPool* createCommandPool(Device* handle, uint queueIndex = 0)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    assert(queueIndex < device.caps.queueCount);
    auto pool = make(CommandPoolState(device, device.queues[queueIndex].kind));
    if (!depthState(pool, DepthStencilState.init))
    {
        reportError("command pool depth state", null);
        destroyCommandPool(cast(CommandPool*) pool);
        return null;
    }
    foreach (uint compare; 0 .. 8)
        foreach (uint write; 0 .. 2)
            if (!depthState(pool, DepthStencilState(depthTest: true, depthWrite: write != 0, depthCompare: cast(CompareOp) compare)))
            {
                reportError("command pool depth state", null);
                destroyCommandPool(cast(CommandPool*) pool);
                return null;
            }
    return cast(CommandPool*) pool;
}

/// `reset_command_pool` (L1212–L1230). Every submitted buffer must have retired.
void resetCommandPool(CommandPool* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto pool = st(handle);
    for (CommandBufferState* commands = pool.first; commands; commands = commands.next)
    {
        assert(!commands.retirement || commands.retirement.signaledValue >= commands.retirementValue,
            "reset_command_pool requires every submitted buffer to have completed");
        if (commands.render) endRenderPass(cast(CommandBuffer*) commands);
        endCompute(commands);
        if (commands.recording) commands.commands.endCommandBuffer();
        commands.recording = false;
        commands.ended = false;
        commands.retirement = null;
        commands.retirementValue = 0;
        for (NativeCommandBuffer* native = commands.nativeBuffers; native; native = native.next) native.allocator.reset();
    }
    pool.nextBuffer = pool.first;
}

/// `destroy_command_pool` (L1232–L1253).
void destroyCommandPool(CommandPool* handle)
{
    auto pool = st(handle);
    if (!pool) return;
    auto autorelease = AutoreleasePool.push();
    resetCommandPool(handle);
    for (CommandBufferState* commands = pool.first; commands;)
    {
        CommandBufferState* next = commands.next;
        destroyContext(pool.device, commands);
        commands = next;
    }
    for (DepthStateChunk* chunk = pool.depthStates; chunk;)
    {
        DepthStateChunk* next = chunk.next;
        foreach (i; 0 .. chunk.count)
            if (chunk.entries[i].state) chunk.entries[i].state.release();
        unmake(chunk);
        chunk = next;
    }
    unmake(pool);
}

/// `begin_commands` (L1255–L1283).
CommandBuffer* beginCommands(CommandPool* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto pool = st(handle);
    CommandBufferState* context = pool.nextBuffer;
    if (context)
        pool.nextBuffer = context.next;
    else
    {
        context = createContext(pool);
        if (!context) return null;
        if (pool.last) pool.last.next = context;
        else pool.first = context;
        pool.last = context;
    }
    assert(!context.recording && !context.ended);
    context.native = context.nativeBuffers;
    context.commands = context.native.buffer;
    context.nativeCount = 1;
    context.commands.beginCommandBufferWithAllocator(context.native.allocator);
    context.arguments.setAddress(0, 0);
    context.arguments.setAddress(0, 1);
    context.arguments.setAddress(0, 2);
    context.timestampCount = 0;
    context.pso = null;
    context.recording = true;
    context.renderContinuation = false;
    return cast(CommandBuffer*) context;
}

/// `end_commands` (L1285–L1295).
void endCommands(CommandBuffer* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording && !commands.render);
    endCompute(commands);
    commands.commands.endCommandBuffer();
    commands.recording = false;
    commands.ended = true;
}

/// `submit` (L1297–L1333): one `commit` of every native buffer, then the
/// queue's own completion event and the caller's timeline point.
GpuError submit(Device* handle, in SubmitDesc desc, uint queueIndex = 0)
    => submitExtended(handle, desc, queueIndex);

/**
P9: `submit` with what a presenter adds and the public API never shows: a
drawable to wait for before the commit and to signal after it. The signal
precedes the program's completion point, as RHQ4 asks of a signal the library
owns. P6's `submitExtended` is the same hook with binary semaphores.
*/
GpuError submitExtended(Device* handle, in SubmitDesc desc, uint queueIndex = 0, MTLDrawable drawable = null)
{
    auto autorelease = AutoreleasePool.push();
    DeviceState* device = st(handle);
    auto completion = st(cast(TimelineSemaphore*) desc.completion.semaphore);
    assert(queueIndex < device.caps.queueCount && completion && completion.device == device);
    Queue* queue = &device.queues[queueIndex];
    if (atomicLoad(device.lost)) return GpuError.deviceLost;
    ++device.submits;
    const injected = device.injectLossAtSubmit && device.submits == device.injectLossAtSubmit;
    if (injected && !device.injectLossAfterSubmit)
    {
        markLost(device);
        return GpuError.deviceLost;
    }
    size_t count = desc.commands.length;
    foreach (commandsHandle; desc.commands)
        count += st(cast(CommandBuffer*) commandsHandle).nativeCount - 1;
    if (queue.submissionCapacity < count)
    {
        queue.submissionCapacity = count;
        queue.submission = cast(void**) realloc(queue.submission, count * (void*).sizeof);
    }
    size_t nativeIndex = 0;
    foreach (commandsHandle; desc.commands)
    {
        auto commands = st(cast(CommandBuffer*) commandsHandle);
        assert(commands.device == device && commands.pool.kind == queue.kind && commands.ended && !commands.retirement);
        commands.retirement = queue.completion;
        commands.retirementValue = queue.submittedValue + 1;
        NativeCommandBuffer* native = commands.nativeBuffers;
        for (uint j = 0; j < commands.nativeCount; ++j, native = native.next)
            queue.submission[nativeIndex++] = cast(void*) native.buffer;
    }
    foreach (ref wait; desc.waits)
    {
        auto semaphore = st(cast(TimelineSemaphore*) wait.semaphore);
        assert(semaphore && semaphore.device == device);
        queue.queue.waitForEvent(semaphore.event, wait.value);
    }
    if (drawable) queue.queue.waitForDrawable(drawable);
    // MetalTools enumerates residency on the CPU during commit without synchronizing concurrent updates.
    if (device.shaderValidation) os_unfair_lock_lock(&device.residencyLock);
    if (count)
    {
        atomicFetchAdd(queue.commits, 1);
        // A commit consumes its options' handlers: register again each time.
        queue.options.addFeedbackHandler(&queue.feedbackBlock);
        queue.queue.commitWithOptions(queue.submission, count, queue.options);
    }
    if (device.shaderValidation) os_unfair_lock_unlock(&device.residencyLock);
    queue.queue.signalEvent(queue.completion, ++queue.submittedValue);
    if (drawable) queue.queue.signalDrawable(drawable);
    queue.queue.signalEvent(completion.event, desc.completion.value);
    if (injected) markLost(device);
    return GpuError.none;
}

// ---------------------------------------------------------------------------
// Recording (L1384–L1852)

/// `set_texture_descriptor_heap` (L1384–L1391): slot 1 of the argument table.
void setTextureDescriptorHeap(CommandBuffer* handle, TextureDescriptorHeap* heap)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording && st(heap).device == commands.device);
    commands.arguments.setAddress(st(heap).base.gpuAddress, 1);
}

/// `set_sampler_descriptor_heap` (L1393–L1400): slot 2 of the argument table.
void setSamplerDescriptorHeap(CommandBuffer* handle, SamplerDescriptorHeap* heap)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording && st(heap).device == commands.device);
    commands.arguments.setAddress(st(heap).buffer.gpuAddress, 2);
}

/// `copy_memory` (L1402–L1414): Metal 4's copy takes buffers and offsets,
/// so both ranges are resolved through the address map.
void copyMemory(CommandBuffer* handle, GpuRange source, GpuRange destination)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(source.size <= destination.size);
    ulong sourceOffset, destinationOffset;
    MTLBuffer sourceBuffer = resolveBuffer(commands.device, source, sourceOffset);
    MTLBuffer destinationBuffer = resolveBuffer(commands.device, GpuRange(destination.gpu, source.size), destinationOffset);
    computeEncoder(commands).copyFromBuffer(sourceBuffer, sourceOffset, destinationBuffer, destinationOffset, source.size);
}

/// `TextureCopy` and `texture_copy` (L1418–L1450).
private struct TextureCopy
{
    MTLOrigin origin;
    MTLSize extent;
    ulong rowPitch;
    ulong imagePitch;
    ulong slicePitch;
    ulong size;
    uint slices;
}

/// ditto
private TextureCopy textureCopy(const(TextureState)* texture, ref const TextureCopyDesc desc)
{
    const TextureFormatInfo format = getTextureFormatInfo(texture.desc.format);
    const uint width = texture.desc.extent.x >> desc.mipLevel;
    const uint height = texture.desc.extent.y >> desc.mipLevel;
    const uint depth = texture.desc.extent.z >> desc.mipLevel;
    TextureCopy copy = {
        origin: MTLOrigin(desc.offset.x, desc.offset.y, desc.offset.z),
        extent: MTLSize(desc.extent.x ? desc.extent.x : (width ? width : 1) - desc.offset.x,
            desc.extent.y ? desc.extent.y : (height ? height : 1) - desc.offset.y,
            desc.extent.z ? desc.extent.z : (depth ? depth : 1) - desc.offset.z),
        slices: desc.sliceCount ? desc.sliceCount : texture.desc.layerCount - desc.baseSlice,
    };
    const ulong rowBytes = ((copy.extent.width + format.blockExtent.x - 1) / format.blockExtent.x) * format.bytesPerBlock;
    const ulong rows = (copy.extent.height + format.blockExtent.y - 1) / format.blockExtent.y;
    copy.rowPitch = desc.rowPitchBytes ? desc.rowPitchBytes : rowBytes;
    copy.imagePitch = copy.rowPitch * rows;
    copy.slicePitch = desc.slicePitchBytes ? desc.slicePitchBytes : copy.imagePitch * copy.extent.depth;
    if (texture.desc.type == TextureType.threeD && desc.slicePitchBytes) copy.imagePitch = desc.slicePitchBytes;
    copy.size = copy.slicePitch * (copy.slices - 1) + copy.imagePitch * (copy.extent.depth - 1) + copy.rowPitch * (rows - 1) + rowBytes;
    return copy;
}

/// `copy_memory_to_texture` (L1453–L1466).
void copyMemoryToTexture(CommandBuffer* handle, GpuRange source, Texture* destination,
    in TextureCopyDesc desc = TextureCopyDesc.init)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    const TextureCopy copy = textureCopy(st(destination), desc);
    assert(source.size >= copy.size);
    ulong offset;
    MTLBuffer buffer = resolveBuffer(commands.device, GpuRange(source.gpu, copy.size), offset);
    foreach (slice; 0 .. copy.slices)
        computeEncoder(commands).copyFromBufferToTexture(buffer, offset + slice * copy.slicePitch, copy.rowPitch,
            copy.imagePitch, copy.extent, st(destination).texture, desc.baseSlice + slice, desc.mipLevel, copy.origin);
}

/// `copy_texture_to_memory` (L1468–L1481).
void copyTextureToMemory(CommandBuffer* handle, Texture* source, GpuRange destination,
    in TextureCopyDesc desc = TextureCopyDesc.init)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    const TextureCopy copy = textureCopy(st(source), desc);
    assert(destination.size >= copy.size);
    ulong offset;
    MTLBuffer buffer = resolveBuffer(commands.device, GpuRange(destination.gpu, copy.size), offset);
    foreach (slice; 0 .. copy.slices)
        computeEncoder(commands).copyFromTextureToBuffer(st(source).texture, desc.baseSlice + slice, desc.mipLevel,
            copy.origin, copy.extent, buffer, offset + slice * copy.slicePitch, copy.rowPitch, copy.imagePitch);
}

/// `barrier` (L1483–L1498): a Metal 4 producer barrier on the compute
/// encoder, which it then ends. `afterAccess` is unused: Metal has no
/// destination-side visibility.
void barrier(CommandBuffer* handle, Stage before, Access beforeAccess, Stage after, Access afterAccess)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(!commands.render, "barriers are recorded outside render passes");
    const ulong source = barrierStages(before, true);
    const ulong destination = barrierStages(after, false);
    // Shared-event completion provides host visibility; a host-only destination blocks no future GPU stages.
    if (!source || !destination) return;
    enum ulong writes = Access.transferWrite | Access.shaderWrite | Access.colorWrite | Access.depthStencilWrite;
    const ulong visibility = (beforeAccess & writes) ? MTL4VisibilityOptionDevice : MTL4VisibilityOptionNone;
    computeEncoder(commands).barrierAfterStages(source, destination, visibility);
    endCompute(commands);
}

/// `write_timestamp` (L1500–L1523).
void writeTimestamp(CommandBuffer* handle, ulong* cpuDestination, Stage stage = Stage.allCommands)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    if (!commands.device.timestampQueryCount) return;
    assert(commands.recording && cpuDestination && commands.timestampCount < commands.device.timestampQueryCount);
    const uint index = commands.timestampCount++;
    commands.timestamps[index].destination = cpuDestination;
    if (commands.render)
    {
        ulong afterStage = MTLRenderStageFragment;
        if (stage == Stage.vertex || stage == Stage.indexInput) afterStage = MTLRenderStageVertex;
        if (stage == Stage.task) afterStage = MTLRenderStageObject;
        if (stage == Stage.mesh) afterStage = MTLRenderStageMesh;
        commands.render.writeTimestamp(MTL4TimestampGranularityPrecise, afterStage,
            commands.timestamps[index].heap, commands.timestamps[index].index);
    }
    else
    {
        endCompute(commands);
        nativeCommands(commands).writeTimestampIntoHeap(commands.timestamps[index].heap, commands.timestamps[index].index);
    }
}

/// `read_timestamps` (L1525–L1548): resolves each contiguous run of a
/// retired buffer's slots on the CPU, with no GPU resolve pass.
void readTimestamps(CommandPool* handle)
{
    auto autorelease = AutoreleasePool.push();
    for (CommandBufferState* commands = st(handle).first; commands; commands = commands.next)
    {
        if (!commands.retirement || !commands.timestampCount) continue;
        assert(commands.retirement.signaledValue >= commands.retirementValue);
        for (uint i = 0; i < commands.timestampCount;)
        {
            TimestampSlot first = commands.timestamps[i];
            uint count = 1;
            while (i + count < commands.timestampCount && commands.timestamps[i + count].heap is first.heap
                && commands.timestamps[i + count].index == first.index + count) ++count;
            NSData data = first.heap.resolveCounterRange(NSRange(first.index, count));
            assert(data && data.length == count * MTL4TimestampHeapEntry.sizeof);
            const values = cast(const(MTL4TimestampHeapEntry)*) data.bytes;
            foreach (j; 0 .. count) *commands.timestamps[i + j].destination = values[j].timestamp;
            i += count;
        }
        commands.timestampCount = 0;
    }
}

/// `load_action` (L1552–L1556).
private ulong loadAction(LoadOp load)
{
    static immutable ulong[3] actions = [MTLLoadActionLoad, MTLLoadActionClear, MTLLoadActionDontCare];
    return actions[load];
}

/// `render_attachment` (L1558–L1567).
private void renderAttachment(T)(T descriptor, RenderViewState* view, LoadOp load, StoreOp store)
{
    auto attachment = as!MTLRenderPassAttachmentDescriptor(descriptor);
    attachment.setTexture(view ? view.texture : null);
    if (!view) return;
    attachment.setLevel(view.mip);
    attachment.setSlice(view.texture.textureType == MTLTextureType3D ? 0 : view.slice);
    attachment.setDepthPlane(view.texture.textureType == MTLTextureType3D ? view.slice : 0);
    attachment.setLoadAction(loadAction(load));
    attachment.setStoreAction(store == StoreOp.store ? MTLStoreActionStore : MTLStoreActionDontCare);
}

/// `same_stencil`, `same_depth` (L1569–L1579).
private bool sameStencil(ref const StencilFaceState a, ref const StencilFaceState b)
    => a.compare == b.compare && a.fail == b.fail && a.pass == b.pass && a.depthFail == b.depthFail;

/// ditto
private bool sameDepth(ref const DepthStencilState a, ref const DepthStencilState b)
    => a.depthTest == b.depthTest && a.depthWrite == b.depthWrite && a.depthCompare == b.depthCompare
        && a.stencilTest == b.stencilTest && a.stencilReadMask == b.stencilReadMask
        && a.stencilWriteMask == b.stencilWriteMask && sameStencil(a.front, b.front) && sameStencil(a.back, b.back);

/// `stencil_descriptor` (L1581–L1589).
private void stencilDescriptor(MTLStencilDescriptor desc, ref const StencilFaceState face, ref const DepthStencilState state)
{
    desc.setStencilCompareFunction(face.compare);
    desc.setStencilFailureOperation(face.fail);
    desc.setDepthFailureOperation(face.depthFail);
    desc.setDepthStencilPassOperation(face.pass);
    desc.setReadMask(state.stencilReadMask);
    desc.setWriteMask(state.stencilWriteMask);
}

/// `depth_state` (L1591–L1620): the pool's cache of `MTLDepthStencilState`
/// objects. The API's dynamic depth-stencil state is a cache lookup here.
private MTLDepthStencilState depthState(CommandPoolState* pool, in DepthStencilState state)
{
    DeviceState* device = pool.device;
    DepthStateChunk** chunk = &pool.depthStates;
    while (*chunk)
    {
        foreach (i; 0 .. (*chunk).count)
            if (sameDepth((*chunk).entries[i].desc, state)) return (*chunk).entries[i].state;
        if ((*chunk).count < 64) break;
        chunk = &(*chunk).next;
    }
    if (!*chunk) *chunk = make!DepthStateChunk();
    MTLDepthStencilDescriptor desc = create!MTLDepthStencilDescriptor();
    desc.setDepthCompareFunction(state.depthTest ? cast(ulong) state.depthCompare : MTLCompareFunctionAlways);
    desc.setDepthWriteEnabled(state.depthWrite && state.depthTest);
    if (state.stencilTest)
    {
        MTLStencilDescriptor front = create!MTLStencilDescriptor();
        MTLStencilDescriptor back = create!MTLStencilDescriptor();
        stencilDescriptor(front, state.front, state);
        stencilDescriptor(back, state.back, state);
        desc.setFrontFaceStencil(front);
        desc.setBackFaceStencil(back);
        front.release();
        back.release();
    }
    MTLDepthStencilState result = device.metal.newDepthStencilStateWithDescriptor(desc);
    desc.release();
    (*chunk).entries[(*chunk).count++] = DepthStateEntry(state, result);
    return result;
}

/// `begin_render_pass` (L1623–L1664). Sets the full-target viewport with Y
/// mirrored, so that clip space matches Vulkan's, and the full scissor.
void beginRenderPass(CommandBuffer* handle, in RenderingDesc desc, RenderingFlags flags = RenderingFlags.none)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording && !commands.render && commands.pool.kind == QueueKind.general && desc.colors.length <= 8);
    endCompute(commands);
    MTL4RenderPassDescriptor pass = commands.pass;
    RenderViewState* area = desc.colors.length ? st(cast(RenderView*) desc.colors[0].renderView)
        : desc.depth.renderView ? st(cast(RenderView*) desc.depth.renderView) : st(cast(RenderView*) desc.stencil.renderView);
    auto colorAttachments = pass.colorAttachments;
    foreach (uint i; 0 .. 8)
    {
        auto attachment = colorAttachments.objectAtIndexedSubscript(i);
        if (i < desc.colors.length)
        {
            const color = &desc.colors[i];
            auto view = st(cast(RenderView*) color.renderView);
            renderAttachment(attachment, view, color.load, color.store);
            attachment.setClearColor(MTLClearColor(color.clear.x, color.clear.y, color.clear.z, color.clear.w));
            if (!area) area = view;
        }
        else
            attachment.setTexture(null);
    }
    renderAttachment(pass.depthAttachment, st(cast(RenderView*) desc.depth.renderView), desc.depth.load, desc.depth.store);
    pass.depthAttachment.setClearDepth(desc.depth.clear);
    renderAttachment(pass.stencilAttachment, st(cast(RenderView*) desc.stencil.renderView), desc.stencil.load, desc.stencil.store);
    pass.stencilAttachment.setClearStencil(desc.stencil.clear);
    assert(area, "a render pass needs at least one attachment");
    const NSUInteger width = area.texture.width >> area.mip;
    const NSUInteger height = area.texture.height >> area.mip;
    pass.setRenderTargetWidth(width ? width : 1);
    pass.setRenderTargetHeight(height ? height : 1);
    commands.renderContinuation = flags != RenderingFlags.none;
    ulong options = (flags & RenderingFlags.suspending) ? MTL4RenderEncoderOptionSuspending : MTL4RenderEncoderOptionNone;
    if (flags & RenderingFlags.resuming) options |= MTL4RenderEncoderOptionResuming;
    commands.render = as!MTL4RenderCommandEncoder(nativeCommands(commands).renderCommandEncoderWithDescriptor(commands.pass, options).retain());
    commands.render.setArgumentTable(commands.arguments, renderStages);
    commands.render.setFrontFacingWinding(MTLWindingCounterClockwise);
    commands.render.setViewport(MTLViewport(0, cast(double)(height ? height : 1), cast(double)(width ? width : 1),
        -cast(double)(height ? height : 1), 0, 1));
    commands.render.setScissorRect(MTLScissorRect(0, 0, width ? width : 1, height ? height : 1));
    commands.render.setDepthStencilState(depthState(commands.pool, DepthStencilState.init));
    commands.pso = null;
}

/// `end_render_pass` (L1666–L1685). A suspended or resumed segment ends its
/// native command buffer, so the next segment starts a new one.
void endRenderPass(CommandBuffer* handle)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.render);
    MTL4RenderPassDescriptor pass = commands.pass;
    commands.render.endEncoding();
    commands.render.release();
    commands.render = null;
    commands.pso = null;
    if (commands.renderContinuation)
    {
        commands.commands.endCommandBuffer();
        commands.commands = null;
    }
    auto colorAttachments = pass.colorAttachments;
    foreach (uint i; 0 .. 8) colorAttachments.objectAtIndexedSubscript(i).setTexture(null);
    pass.depthAttachment.setTexture(null);
    pass.stencilAttachment.setTexture(null);
}

/// `set_viewport` (L1687–L1696), Y mirrored. A no-op outside a render pass.
void setViewport(CommandBuffer* handle, in Viewport viewport)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording);
    if (!commands.render) return;
    commands.render.setViewport(MTLViewport(viewport.x, cast(double) viewport.y + viewport.height, viewport.width,
        -cast(double) viewport.height, viewport.minDepth, viewport.maxDepth));
}

/// `set_scissor` (L1698–L1706). A no-op outside a render pass.
void setScissor(CommandBuffer* handle, in Scissor scissor)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording);
    if (!commands.render) return;
    commands.render.setScissorRect(MTLScissorRect(cast(NSUInteger) scissor.x, cast(NSUInteger) scissor.y,
        scissor.width, scissor.height));
}

/// `set_depth_stencil` (L1708–L1718).
void setDepthStencil(CommandBuffer* handle, in DepthStencilState state)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.recording);
    MTLDepthStencilState depth = depthState(commands.pool, state);
    if (!commands.render) return;
    commands.render.setDepthStencilState(depth);
    commands.render.setStencilReferenceValues(state.front.reference, state.back.reference);
}

/// `bind_pso` (L1720–L1742). A graphics PSO carries its rasterization state.
void bindPso(CommandBuffer* handle, const(PSO)* psoHandle)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    auto pso = st(psoHandle);
    assert(commands.recording && pso.device == commands.device);
    commands.pso = pso;
    if (pso.compute)
    {
        assert(!commands.render);
        if (commands.compute) commands.compute.setComputePipelineState(cast() pso.compute);
        else computeEncoder(commands);
    }
    else
    {
        assert(commands.render, "bind a graphics PSO inside a render pass");
        commands.render.setRenderPipelineState(cast() pso.render);
        commands.render.setCullMode(pso.rasterization.cull == CullMode.none ? MTLCullModeNone
            : pso.rasterization.cull == CullMode.clockwise ? MTLCullModeBack : MTLCullModeFront);
        commands.render.setDepthBias(pso.rasterization.depthBiasConstant, pso.rasterization.depthBiasSlope,
            pso.rasterization.depthBiasClamp);
    }
}

/// `root_data` (L1746–L1751): the root pointer goes to argument-table slot 0.
pragma(inline, true)
private void rootData(CommandBufferState* commands, const(void)* root)
{
    if (!root) return;
    assert((cast(size_t) root & 15) == 0, "a root must be 16-byte aligned");
    commands.arguments.setAddress(cast(ulong) root, 0);
}

/// `draw` (L1754–L1763).
void draw(CommandBuffer* handle, const(void)* root, uint vertexCount, uint instanceCount = 1,
    uint firstVertex = 0, uint firstInstance = 0)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.render && commands.pso);
    rootData(commands, root);
    commands.render.drawPrimitives(MTLPrimitiveTypeTriangle, firstVertex, vertexCount, instanceCount, firstInstance);
}

/// `draw_indexed` (L1765–L1778): Metal 4 takes the index buffer as an address.
void drawIndexed(CommandBuffer* handle, const(void)* root, GpuRange indices, IndexType type, uint indexCount,
    uint instanceCount = 1, uint firstIndex = 0, int vertexOffset = 0, uint firstInstance = 0)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.render && commands.pso);
    rootData(commands, root);
    const ulong offset = firstIndex * (type == IndexType.uint16 ? 2u : 4u);
    commands.render.drawIndexedPrimitives(MTLPrimitiveTypeTriangle, indexCount,
        type == IndexType.uint16 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32,
        cast(ulong) indices.gpu + offset, indices.size - offset, instanceCount, vertexOffset, firstInstance);
}

/// `draw_indirect` (L1780–L1791): one native indirect draw per `drawCount`.
void drawIndirect(CommandBuffer* handle, const(void)* root, GpuRange arguments, uint drawCount = 1, uint stride = 0)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.render && commands.pso);
    rootData(commands, root);
    if (!stride) stride = mtlDrawPrimitivesIndirectArgumentsSize;
    foreach (i; 0 .. drawCount)
        commands.render.drawPrimitivesIndirect(MTLPrimitiveTypeTriangle, cast(ulong) arguments.gpu + i * stride);
}

/// `draw_indexed_indirect` (L1793–L1806).
void drawIndexedIndirect(CommandBuffer* handle, const(void)* root, GpuRange indices, IndexType type,
    GpuRange arguments, uint drawCount = 1, uint stride = 0)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.render && commands.pso);
    rootData(commands, root);
    if (!stride) stride = mtlDrawIndexedPrimitivesIndirectArgumentsSize;
    foreach (i; 0 .. drawCount)
        commands.render.drawIndexedPrimitivesIndirect(MTLPrimitiveTypeTriangle,
            type == IndexType.uint16 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32,
            cast(ulong) indices.gpu, indices.size, cast(ulong) arguments.gpu + i * stride);
}

/// `dispatch` (L1808–L1816): threadgroup size from the PSO.
void dispatch(CommandBuffer* handle, const(void)* root, Uint32x3 groupCount)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.pso && commands.pso.compute);
    rootData(commands, root);
    computeEncoder(commands).dispatchThreadgroups(metalSize(groupCount), commands.pso.threads);
}

/// `dispatch_indirect` (L1818–L1827).
void dispatchIndirect(CommandBuffer* handle, const(void)* root, GpuRange arguments)
{
    auto autorelease = AutoreleasePool.push();
    auto commands = st(handle);
    assert(commands.pso && commands.pso.compute);
    rootData(commands, root);
    computeEncoder(commands).dispatchThreadgroupsWithIndirectBuffer(cast(ulong) arguments.gpu, commands.pso.threads);
}
