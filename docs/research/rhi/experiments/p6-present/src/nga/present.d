/**
P6: presentation for the RHI, as a layer beside it rather than inside
`createDevice`.

The original puts the window in `DeviceDesc.window` and the swapchain inside
the device (`acquire`, `submit_and_present`, `set_swapchain_format`,
`get_drawable_extent`). Here a device is made able to present
(`DeviceDesc.presentation`) and a $(LREF Presenter) attaches one window to
it, built on `sparkles:vulkan-wsi`: its surface creation for every
`sparkles:wsi` backend, its `Swapchain` (extent policy for surfaces with no
size of their own, pre-rotation, alpha, present modes, retirement of old
handles) and its `PresentWait`. What the presenter adds is the RHI's side:

$(UL
$(LI Swapchain images are RHI `RenderView`s and `Texture`s, so a frame is
    drawn, copied and read back like any other target.)
$(LI The public API has timelines only. The binary semaphores Vulkan's WSI
    insists on — one an acquire signals, one a present waits on — belong to a
    $(I presentation context) and never leave this module: $(LREF
    Presenter.present) adds them to the application's own submission
    (`submitExtended`), next to its timeline completion point.)
$(LI A context is reused when its submission's timeline point is reached and
    its present fence (`VK_KHR_swapchain_maintenance1`) is signalled; an old
    swapchain and its views are destroyed when no pending present names its
    generation. No resize waits for the frames in flight.)
$(LI Device loss is a value: `deviceLost` from acquire, present and the waits,
    and the device stays lost (`nga.vulkan.state.isLost`).)
)

A window system whose connection the driver borrows (Wayland) is passed as
`io`, anything with `beginNativeIo`/`endNativeIo`; every call that may talk
to the display is bracketed with them, as in `sparkles.vulkan_wsi.presenter`.
*/
module nga.present;

import core.stdc.stdio : fprintf, stderr;
import core.stdc.stdlib : getenv;
import core.stdc.string : memset;

import sparkles.vulkan : DeviceCommands, GlobalCommands, InstanceCommands, PFN_vkGetInstanceProcAddr, vkInfo;
import sparkles.vulkan.vulkan_c;
import sparkles.vulkan_wsi.frame : decideAcquire;
import sparkles.vulkan_wsi.surface : createNativeSurface;
import sparkles.vulkan_wsi.swapchain : Swapchain, SwapchainResize;
import sparkles.wsi.connection : NativeConnection;
import sparkles.wsi.handles : NativeHandles;
import sparkles.wsi.types : PhysicalSize;

import nga.api;
import nga.vulkan.backend : submitExtended, waitTimeline, queryTimeline;
import nga.vulkan.commands : vk;
import nga.vulkan.state;

/**
The context `sparkles:vulkan-wsi`'s `Swapchain` asks for, over an RHI device:
its instance and device command tables (loaded through the device's own
handles), the surface and queue zero. The flags opt into what the device
enabled; present timing stays off.
*/
struct WsiContext
{
    InstanceCommands instance;
    DeviceCommands device;
    VkPhysicalDevice physicalDevice;
    VkSurfaceKHR surface;
    VkQueue queue;
    bool surfaceCapabilities2;
    bool surfaceMaintenance1;
    bool swapchainMaintenance1;
    bool presentWait;
    bool presentWait2;
    enum bool presentTiming = false;
    enum bool presentAtAbsoluteTime = false;
}

/// How a $(LREF Presenter) presents.
struct PresenterDesc
{
    /**
    The images' format. `undefined` keeps `sparkles:vulkan-wsi`'s choice
    (`B8G8R8A8_UNORM` or `R8G8B8A8_UNORM`, non-linear sRGB colour space: the
    shader writes encoded values). An sRGB storage format (`bgra8Srgb`)
    encodes linear shader output; it must be one the surface offers.
    */
    Format format = Format.undefined;
    /// FIFO is the only mode Vulkan guarantees, and paces by the display.
    VkPresentModeKHR presentMode = VK_PRESENT_MODE_FIFO_KHR;
    /// Presentation contexts: frames between acquire and the end of their
    /// present. 2–8.
    uint contexts = 3;
    /**
    Rebuild when the window's size changes. Without it, only the driver's
    out-of-date and suboptimal results rebuild — which a surface with no
    size of its own (Wayland) never reports.
    */
    bool followWindowSize = true;
}

/// What an acquire came to.
enum PresentStatus : ubyte
{
    ok,          /// a frame: draw into it and $(LREF Presenter.present) it
    paused,      /// the window has no area (minimised, zero size): draw nothing
    timeout,     /// a bounded acquire found no image yet
    deviceLost,  /// the device is lost: rebuild everything
    surfaceLost, /// the surface is gone: make a new presenter for the window
    failed,      /// anything else, reported through the error callback
}

/// A swapchain image, as the RHI sees it.
struct PresentFrame
{
    RenderView* view;   /// a colour attachment, in `GENERAL` until present
    Texture* texture;   /// the same image, for copies (a readback)
    Uint32x2 extent;
    Format format;
    uint image;         /// the swapchain's index
    ulong generation;   /// which swapchain: bumped by every rebuild
    bool suboptimal;    /// draw and present it; the swapchain is rebuilt next
}

/// ditto
struct AcquireResult
{
    PresentStatus status;
    PresentFrame frame;
}

/// What a presenter has done.
struct PresenterStats
{
    uint acquired;
    uint presented;
    uint rebuilds;           /// swapchains made, the first included
    uint acquireOutOfDate;
    uint acquireSuboptimal;
    uint presentOutOfDate;
    uint presentSuboptimal;
    uint paused;             /// acquires answered `paused`
    uint swapchainsDestroyed; /// old swapchains reaped
    uint contextWaits;       /// acquires that had to wait for a context
    /// The surface's `currentExtent` at the last rebuild: `uint.max` where
    /// the surface has no size of its own and the window's decides
    /// (Wayland) — the case the original's `recreate_swapchain` refuses.
    uint surfaceWidth, surfaceHeight;
}

// One presentation context: the binary semaphores and the fence a frame
// needs between acquire and the end of its present.
private struct PresentContext
{
    VkSemaphore acquired;   // signalled by the acquire, waited by the frame's submit
    VkSemaphore rendered;   // signalled by the submit, waited by the present
    VkFence presented;      // signalled when the present is done with both
    VkCommandBuffer epilogue; // GENERAL -> PRESENT_SRC, after the application's buffers
    TimelinePoint submitted; // the frame's completion point
    ulong generation;       // the swapchain it presented to
    bool presentPending;
}

// A swapchain's views and textures, kept until no present names it.
private struct ImageSet
{
    ulong generation;
    uint count;
    RenderViewState*[maxSwapchainImages] views;
    TextureState*[maxSwapchainImages] textures;
}

/// ditto
/**
Room in an array of `length` retired image sets holding `count`: when it is
full, waits for every presentation context (`waitAll`), then collects
(`collectNow`, which may lower `count`). `ok` only once there is room; any
failure is returned as it came — `deviceLost`, `timeout`, `failed` — and an
array still full after a clean collection is `failed`. Separate from
`Presenter` so that `p6 loss` can drive it with failures on demand.
*/
PresentStatus makeRoom(scope PresentStatus delegate() nothrow waitAll, scope GpuError delegate() nothrow collectNow,
    ref const uint count, size_t length) @system nothrow
{
    if (count < length)
        return PresentStatus.ok;
    const waited = waitAll();
    if (waited != PresentStatus.ok)
        return waited;
    const collected = collectNow();
    if (collected == GpuError.deviceLost)
        return PresentStatus.deviceLost;
    if (collected != GpuError.none)
        return PresentStatus.failed;
    return count < length ? PresentStatus.ok : PresentStatus.failed;
}

struct Presenter
{
    private DeviceState* d;
    private WsiContext wsi;
    private Swapchain sc;
    private PresenterDesc config;
    private VkCommandPool pool;
    private PresentContext[maxSwapchainImages] contexts;
    private uint next;
    private ImageSet current;
    private ImageSet[8] retired;
    private uint retiredCount;
    private ulong generation;
    private bool stale;
    private bool acquired;
    private uint acquiredImage;
    private PresentContext* acquiredContext;
    private PhysicalSize lastSize;
    PresenterStats stats; ///
    /// The newest present id handed out, and the newest known shown.
    ulong lastPresentId;
    ulong completedPresentId; /// ditto

    @disable this(this);

    /// Whether presents carry ids that $(LREF waitPresented) can wait on.
    bool canWaitPresented() const nothrow @nogc => d !is null && d.presentWait;

    /// The swapchain's format, once one exists.
    Format format() const nothrow @nogc => fromVk(sc.format);

    /**
    Attaches the window `handles` names to `device`, which must have been
    made with `DeviceDesc.presentation`. Makes the surface, checks that queue
    zero presents to it, and makes the contexts; the swapchain comes with
    the first $(LREF acquire), at the window's size then.
    */
    static GpuError create(Io = typeof(null))(ref Presenter p, Device* device, in NativeHandles handles,
        in PresenterDesc desc = PresenterDesc.init, Io io = null) @system nothrow
    {
        auto state = st(device);
        assert(state && state.presentation, "the device was made without DeviceDesc.presentation");
        assert(desc.contexts >= 2 && desc.contexts <= maxSwapchainImages);
        if (!state.swapchainMaintenance1)
        {
            // The fence a present signals is what makes its semaphores and
            // an old swapchain reusable without a device-wide wait.
            if (errorCallback) errorCallback("P6 presentation needs VK_KHR_swapchain_maintenance1.", false);
            return GpuError.unsupported;
        }
        p.d = state;
        p.config = desc;
        const global = GlobalCommands.load(cast(PFN_vkGetInstanceProcAddr) vk.getInstanceProcAddr);
        p.wsi.instance = InstanceCommands.load(global, state.instance);
        p.wsi.device = DeviceCommands.load(p.wsi.instance, state.device);
        p.wsi.physicalDevice = state.physicalDevice;
        p.wsi.queue = state.queues[0].queue;
        p.wsi.surfaceCapabilities2 = state.surfaceCapabilities2;
        p.wsi.surfaceMaintenance1 = state.surfaceMaintenance1;
        p.wsi.swapchainMaintenance1 = state.swapchainMaintenance1;
        p.wsi.presentWait = state.presentWait;
        p.wsi.presentWait2 = false; // vulkan-wsi's present-id-2 path is not used here

        auto lent = borrow(io);
        if (!lent.held) return GpuError.driverError;
        auto surface = createNativeSurface(p.wsi.instance, handles);
        VkBool32 presentable = VK_FALSE;
        if (!surface.hasError)
        {
            p.wsi.surface = surface.value;
            p.wsi.instance.getPhysicalDeviceSurfaceSupportKHR(state.physicalDevice,
                state.queues[0].familyIndex, p.wsi.surface, &presentable);
        }
        giveBack(io, lent.value);
        if (surface.hasError)
        {
            if (errorCallback) errorCallback("vkCreate*SurfaceKHR failed for the window.", false);
            return GpuError.unsupported;
        }
        if (!presentable)
        {
            // The original asks this while it picks the device; a device
            // made before its windows can only refuse the window.
            if (errorCallback) errorCallback("Queue zero cannot present to this window's surface.", false);
            p.destroy(io);
            return GpuError.unsupported;
        }

        VkCommandPoolCreateInfo poolInfo = {
            sType: VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            flags: VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            queueFamilyIndex: state.queues[0].familyIndex,
        };
        GpuError error = errorFromVk(vk.createCommandPool(state.device, &poolInfo, null, &p.pool), "vkCreateCommandPool");
        foreach (ref c; p.contexts[0 .. desc.contexts])
        {
            if (error != GpuError.none) break;
            VkSemaphoreCreateInfo semaphoreInfo = { sType: VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
            VkFenceCreateInfo fenceInfo = { sType: VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
            VkCommandBufferAllocateInfo allocateInfo = {
                sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                commandPool: p.pool,
                level: VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                commandBufferCount: 1,
            };
            error = errorFromVk(vk.createSemaphore(state.device, &semaphoreInfo, null, &c.acquired), "vkCreateSemaphore");
            if (error == GpuError.none)
                error = errorFromVk(vk.createSemaphore(state.device, &semaphoreInfo, null, &c.rendered), "vkCreateSemaphore");
            if (error == GpuError.none)
                error = errorFromVk(p.wsi.device.createFence(state.device, &fenceInfo, null, &c.presented), "vkCreateFence");
            if (error == GpuError.none)
                error = errorFromVk(vk.allocateCommandBuffers(state.device, &allocateInfo, &c.epilogue),
                    "vkAllocateCommandBuffers");
        }
        if (error != GpuError.none)
            p.destroy(io);
        return error;
    }

    /**
    `acquire`: the next image to draw into, at `window`'s size (the surface's
    own size where it has one). Records the image's transition to `GENERAL`
    into `commands`, which must then be submitted by $(LREF present).

    Rebuilds the swapchain first when it is stale (an out-of-date or
    suboptimal result, or another size) — without waiting for the frames in
    flight: the old swapchain and its views stay until no present names
    them. A zero `window` is `paused` and touches nothing.
    */
    AcquireResult acquire(Io = typeof(null))(CommandBuffer* commands, PhysicalSize window, Io io = null,
        ulong timeoutNs = ulong.max) @system nothrow
    {
        assert(d && !acquired, "acquire twice without a present");
        if (isLost(*d))
            return AcquireResult(PresentStatus.deviceLost);
        const collected = collect();
        if (collected == GpuError.deviceLost)
            return AcquireResult(PresentStatus.deviceLost);
        if (collected != GpuError.none)
            return AcquireResult(PresentStatus.failed);
        if (window.width == 0 || window.height == 0)
        {
            // A surface with no size of its own (Wayland) reports none
            // either; only the window can say it is minimised.
            ++stats.paused;
            return AcquireResult(PresentStatus.paused);
        }
        if (window != lastSize)
        {
            stale = stale || (sc.handle !is null && config.followWindowSize);
            lastSize = window;
        }

        PresentContext* c = &contexts[next];
        if (c.presentPending || c.submitted.semaphore)
        {
            ++stats.contextWaits;
            trace("acquire: wait for the context");
            const status = waitContext(*c, timeoutNs);
            if (status != PresentStatus.ok)
                return AcquireResult(status);
        }

        foreach (attempt; 0 .. 3)
        {
            if (sc.handle is null || stale)
            {
                trace("acquire: rebuild");
                const status = rebuild(window, io);
                if (status != PresentStatus.ok)
                    return AcquireResult(status);
            }
            uint image;
            auto lent = borrow(io);
            if (!lent.held) return AcquireResult(PresentStatus.failed);
            trace("acquire: vkAcquireNextImageKHR");
            const VkResult result = wsi.device.acquireNextImageKHR(d.device, sc.handle, timeoutNs,
                c.acquired, null, &image);
            giveBack(io, lent.value);
            if (result == VK_ERROR_DEVICE_LOST)
            {
                markLost(*d);
                return AcquireResult(PresentStatus.deviceLost);
            }
            if (result == VK_ERROR_SURFACE_LOST_KHR)
                return AcquireResult(PresentStatus.surfaceLost);
            const decision = decideAcquire(result);
            if (decision.failed)
            {
                errorFromVk(result, "vkAcquireNextImageKHR");
                return AcquireResult(PresentStatus.failed);
            }
            if (result == VK_ERROR_OUT_OF_DATE_KHR)
            {
                ++stats.acquireOutOfDate;
                stale = true;
                continue; // no image, no signal: rebuild and try again
            }
            if (!decision.proceed)
                return AcquireResult(PresentStatus.timeout);
            if (result == VK_SUBOPTIMAL_KHR)
            {
                // The semaphore is signalled: this frame must be drawn and
                // presented; the rebuild comes before the next one.
                ++stats.acquireSuboptimal;
                stale = true;
            }
            recordAcquireBarrier(commands, image);
            acquired = true;
            acquiredImage = image;
            acquiredContext = c;
            ++stats.acquired;
            return AcquireResult(PresentStatus.ok, PresentFrame(
                view: cast(RenderView*) current.views[image],
                texture: cast(Texture*) current.textures[image],
                extent: Uint32x2(sc.extent.width, sc.extent.height),
                format: fromVk(sc.format),
                image: image,
                generation: generation,
                suboptimal: result == VK_SUBOPTIMAL_KHR));
        }
        return AcquireResult(PresentStatus.failed);
    }

    /**
    `submit_and_present`: submits `desc` on queue zero — the application's
    buffers, one of which recorded the acquire, then the transition to
    `PRESENT_SRC` — with the acquired image's semaphore waited and its
    rendered semaphore signalled beside `desc.completion`, then presents.
    With present ids, the present carries the next id, returned in `id`.

    An out-of-date or suboptimal present marks the swapchain stale; the
    frame's submission happened either way, so `desc.completion` is
    signalled. `deviceLost` when the submission or the present reports loss.
    */
    GpuError present(Io = typeof(null))(in SubmitDesc desc, Io io, out ulong id) @system nothrow
    {
        assert(d && acquired, "present without an acquire");
        acquired = false;
        PresentContext* c = acquiredContext;
        const uint image = acquiredImage;
        // Sticky loss (RHQ6): no driver call, not even the epilogue's
        // recording, once the device is lost.
        if (isLost(*d))
            return GpuError.deviceLost;

        VkCommandBufferBeginInfo begin = {
            sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
            flags: VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
        };
        vk.beginCommandBuffer(c.epilogue, &begin);
        VkImageMemoryBarrier2 barrier = {
            sType: VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
            srcStageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
            srcAccessMask: VK_ACCESS_2_MEMORY_WRITE_BIT,
            dstStageMask: VK_PIPELINE_STAGE_2_NONE,
            oldLayout: VK_IMAGE_LAYOUT_GENERAL,
            newLayout: VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
            srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
            dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
            image: sc.images[image],
            subresourceRange: VkImageSubresourceRange(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1),
        };
        // The validation run's positive control: `P6_BREAK_PRESENT_LAYOUT=1`
        // presents the image in `GENERAL`, which the layer must report.
        if (getenv("P6_BREAK_PRESENT_LAYOUT"))
            barrier.newLayout = VK_IMAGE_LAYOUT_GENERAL;
        VkDependencyInfo dependency = {
            sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
            imageMemoryBarrierCount: 1,
            pImageMemoryBarriers: &barrier,
        };
        vk.cmdPipelineBarrier2(c.epilogue, &dependency);
        vk.endCommandBuffer(c.epilogue);

        VkSemaphoreSubmitInfo wait = {
            sType: VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
            semaphore: c.acquired,
            stageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        };
        VkSemaphoreSubmitInfo signal = {
            sType: VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
            semaphore: c.rendered,
            stageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        };
        VkCommandBuffer epilogue = c.epilogue;
        const GpuError submitted = submitExtended(cast(Device*) d, desc, 0, (&wait)[0 .. 1], (&signal)[0 .. 1],
            (&epilogue)[0 .. 1]);
        if (submitted != GpuError.none)
            return submitted; // lost or out of memory: nothing was queued
        c.submitted = cast(TimelinePoint) desc.completion;
        c.generation = generation;

        wsi.device.resetFences(d.device, 1, &c.presented);
        VkSwapchainPresentFenceInfoKHR fenceInfo = {
            sType: VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_FENCE_INFO_KHR,
            swapchainCount: 1,
            pFences: &c.presented,
        };
        ulong presentId = d.presentWait ? ++lastPresentId : 0;
        VkPresentIdKHR idInfo = {
            sType: VK_STRUCTURE_TYPE_PRESENT_ID_KHR,
            pNext: &fenceInfo,
            swapchainCount: 1,
            pPresentIds: &presentId,
        };
        VkSwapchainKHR handle = sc.handle;
        uint index = image;
        VkPresentInfoKHR info = {
            sType: VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
            pNext: presentId ? cast(void*) &idInfo : cast(void*) &fenceInfo,
            waitSemaphoreCount: 1,
            pWaitSemaphores: &c.rendered,
            swapchainCount: 1,
            pSwapchains: &handle,
            pImageIndices: &index,
        };
        auto lent = borrow(io);
        if (!lent.held) return GpuError.driverError;
        trace("present: vkQueuePresentKHR");
        const VkResult result = wsi.device.queuePresentKHR(wsi.queue, &info);
        trace("present: returned");
        giveBack(io, lent.value);
        // As the original: the present is pending whatever it returned — its
        // semaphore wait was queued, and the fence reports its end.
        c.presentPending = result != VK_ERROR_DEVICE_LOST;
        next = (next + 1) % config.contexts;
        id = presentId;
        if (result == VK_ERROR_DEVICE_LOST)
        {
            markLost(*d);
            return GpuError.deviceLost;
        }
        if (result == VK_ERROR_OUT_OF_DATE_KHR)
        {
            ++stats.presentOutOfDate;
            stale = true;
            return GpuError.none;
        }
        if (result == VK_SUBOPTIMAL_KHR)
        {
            ++stats.presentSuboptimal;
            stale = true;
        }
        else if (result != VK_SUCCESS)
            return errorFromVk(result, "vkQueuePresentKHR");
        ++stats.presented;
        return GpuError.none;
    }

    /// ditto
    GpuError present(Io = typeof(null))(in SubmitDesc desc, Io io = null) @system nothrow
    {
        ulong id;
        return present(desc, io, id);
    }

    /**
    Waits up to `timeoutNs` for the present tagged `id` to be shown
    (`VK_KHR_present_wait`): the pacing primitive. `timeout` while it is
    not, `unsupported` without present ids.
    */
    GpuError waitPresented(Io = typeof(null))(ulong id, ulong timeoutNs = ulong.max, Io io = null) @system nothrow
    {
        if (!canWaitPresented)
            return GpuError.unsupported;
        if (isLost(*d))
            return GpuError.deviceLost;
        if (id <= completedPresentId)
            return GpuError.none;
        // On Wayland the wait reads the display (presentation feedback):
        // without the borrow it blocks behind sparkles:wsi's prepared read,
        // forever. Found the hard way: a `--pace wait` run hung on RADV.
        auto lent = borrow(io);
        if (!lent.held) return GpuError.driverError;
        const VkResult result = wsi.device.waitForPresentKHR(d.device, sc.handle, id, timeoutNs);
        giveBack(io, lent.value);
        if (result == VK_TIMEOUT)
            return GpuError.timeout;
        if (result == VK_SUCCESS || result == VK_SUBOPTIMAL_KHR)
        {
            completedPresentId = id;
            return GpuError.none;
        }
        if (result == VK_ERROR_OUT_OF_DATE_KHR)
            return GpuError.none; // the swapchain was replaced; its ids are moot
        return lossAware(*d, result, "vkWaitForPresentKHR");
    }

    /**
    Destroys everything: drains the device's queue first (a lost device
    answers at once), so nothing in flight still names an image.
    */
    void destroy(Io = typeof(null))(Io io = null) @system nothrow
    {
        if (d is null) return;
        vk.deviceWaitIdle(d.device);
        foreach (ref c; contexts)
        {
            if (c.acquired) vk.destroySemaphore(d.device, c.acquired, null);
            if (c.rendered) vk.destroySemaphore(d.device, c.rendered, null);
            if (c.presented) wsi.device.destroyFence(d.device, c.presented, null);
            c = PresentContext.init;
        }
        if (pool) vk.destroyCommandPool(d.device, pool, null);
        pool = null;
        foreach (ref r; retired[0 .. retiredCount])
            destroyImages(r);
        retiredCount = 0;
        destroyImages(current);
        auto lent = borrow(io);
        sc.destroy(wsi);
        if (wsi.surface) wsi.instance.destroySurfaceKHR(d.instance, wsi.surface, null);
        giveBack(io, lent.value);
        wsi.surface = null;
        d = null;
    }

private:
    // Polls every pending context (fence and timeline) and destroys each old
    // swapchain no pending present names. A fence query that fails ends it:
    // `deviceLost` (and the device is then lost) or the error, with nothing
    // destroyed.
    GpuError collect() @system nothrow
    {
        ulong oldestPending = generation;
        foreach (ref c; contexts[0 .. config.contexts])
        {
            if (c.presentPending)
            {
                const VkResult status = wsi.device.getFenceStatus(d.device, c.presented);
                if (status == VK_SUCCESS)
                    c.presentPending = false;
                else if (status != VK_NOT_READY)
                    return lossAware(*d, status, "vkGetFenceStatus (present)");
            }
            if (c.presentPending && c.generation < oldestPending)
                oldestPending = c.generation;
        }
        if (retiredCount == 0) return GpuError.none;
        // Swapchains are retired in generation order: reap from the front.
        uint kept = 0;
        foreach (ref r; retired[0 .. retiredCount])
        {
            if (r.generation < oldestPending)
            {
                destroyImages(r);
                ++stats.swapchainsDestroyed;
            }
            else
                retired[kept++] = r;
        }
        retiredCount = kept;
        sc.reapThrough(wsi, oldestPending - 1);
        return GpuError.none;
    }

    // Waits for context `c`'s previous frame: its submission (the acquire
    // semaphore is free) and its present (the rendered semaphore is).
    PresentStatus waitContext(ref PresentContext c, ulong timeoutNs) @system nothrow
    {
        if (c.submitted.semaphore)
        {
            const error = waitTimeline(c.submitted, timeoutNs);
            if (error == GpuError.deviceLost) return PresentStatus.deviceLost;
            if (error == GpuError.timeout) return PresentStatus.timeout;
            if (error != GpuError.none) return PresentStatus.failed;
            c.submitted = TimelinePoint.init;
        }
        if (c.presentPending)
        {
            // A present fence may need the display read, as a present wait
            // does: a bounded wait, then the caller pumps and comes back.
            const VkResult result = wsi.device.waitForFences(d.device, 1, &c.presented, VK_TRUE, timeoutNs);
            if (result == VK_TIMEOUT) return PresentStatus.timeout;
            if (lossAware(*d, result, "vkWaitForFences (present)") != GpuError.none)
                return isLost(*d) ? PresentStatus.deviceLost : PresentStatus.failed;
            c.presentPending = false;
        }
        return PresentStatus.ok;
    }

    // Makes the first swapchain, or the next one. The old one is retired,
    // not destroyed: `collect` destroys it once no present names it.
    PresentStatus rebuild(Io)(PhysicalSize window, Io io) @system nothrow
    {
        // Room to retire the current images comes first: a rebuild that then
        // could not retire them would leave a new swapchain with the old views.
        const room = roomToRetire();
        if (room != PresentStatus.ok)
            return room;
        auto lent = borrow(io);
        if (!lent.held) return PresentStatus.failed;
        sc.epoch = generation; // stamps the handle `recreate` retires
        {
            VkSurfaceCapabilitiesKHR caps;
            if (wsi.instance.getPhysicalDeviceSurfaceCapabilitiesKHR(d.physicalDevice, wsi.surface, &caps) == VK_SUCCESS)
            {
                stats.surfaceWidth = caps.currentExtent.width;
                stats.surfaceHeight = caps.currentExtent.height;
            }
        }
        sc.wantsTransferSource = true; // the experiment reads its images back
        bool rebuilt;
        string failure;
        if (sc.handle is null)
        {
            auto made = Swapchain.create(sc, wsi, window, PhysicalSize.init, config.presentMode);
            failure = made.hasError ? made.error.message : null;
            rebuilt = !made.hasError;
        }
        else
        {
            auto made = Swapchain.recreate(sc, wsi, window, true, PhysicalSize.init, config.presentMode);
            failure = made.hasError ? made.error.message : null;
            rebuilt = !made.hasError && made.value == SwapchainResize.rebuilt;
        }
        // `Swapchain.create` picks the format itself; an explicit one is
        // asked of the surface and the swapchain made again for it. The
        // first handle never had views or presents, so the next `collect`
        // destroys it.
        if (rebuilt && config.format != Format.undefined && fromVk(sc.format) != config.format)
        {
            sc.format = toVk(config.format);
            auto again = Swapchain.recreate(sc, wsi, window, true, PhysicalSize.init, config.presentMode);
            failure = again.hasError ? again.error.message : null;
            rebuilt = !again.hasError;
        }
        giveBack(io, lent.value);
        if (!rebuilt)
        {
            if (failure.length && errorCallback)
                errorCallback("vulkan-wsi Swapchain.create/recreate failed.", false);
            return failure.length ? PresentStatus.failed : PresentStatus.paused;
        }
        if (current.count) retireImages();
        ++generation;
        stale = false;
        ++stats.rebuilds;
        return makeImages() ? PresentStatus.ok : PresentStatus.failed;
    }

    // Too many swapchains in flight: waits for every present and collects,
    // before the rebuild (see `makeRoom`).
    PresentStatus roomToRetire() @system nothrow
    {
        if (!current.count)
            return PresentStatus.ok;
        return makeRoom(() {
            foreach (ref c; contexts[0 .. config.contexts])
            {
                const status = waitContext(c, ulong.max);
                if (status != PresentStatus.ok)
                    return status;
            }
            return PresentStatus.ok;
        }, () => collect(), retiredCount, retired.length);
    }

    void retireImages() @system nothrow
    {
        assert(retiredCount < retired.length, "rebuild makes room first (roomToRetire)");
        retired[retiredCount++] = current;
        current = ImageSet.init;
    }

    bool makeImages() @system nothrow
    {
        current.generation = generation;
        current.count = cast(uint) sc.images.length;
        assert(current.count <= maxSwapchainImages);
        const format = fromVk(sc.format);
        foreach (i, image; sc.images)
        {
            VkImageViewCreateInfo viewInfo = {
                sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                image: image,
                viewType: VK_IMAGE_VIEW_TYPE_2D,
                format: sc.format,
                subresourceRange: VkImageSubresourceRange(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1),
            };
            auto view = make(RenderViewState(d, null, sc.extent.width, sc.extent.height));
            if (errorFromVk(vk.createImageView(d.device, &viewInfo, null, &view.view), "vkCreateImageView (swapchain)")
                != GpuError.none)
            {
                unmake(view);
                return false;
            }
            current.views[i] = view;
            current.textures[i] = make(TextureState(d, image, sc.extent.width, sc.extent.height, 1, 1,
                TextureType.twoD, format));
        }
        return true;
    }

    void destroyImages(ref ImageSet set) @system nothrow
    {
        foreach (i; 0 .. set.count)
        {
            if (set.views[i])
            {
                vk.destroyImageView(d.device, set.views[i].view, null);
                unmake(set.views[i]);
            }
            unmake(set.textures[i]); // the image is the swapchain's
        }
        set = ImageSet.init;
    }

    void recordAcquireBarrier(CommandBuffer* commands, uint image) @system nothrow
    {
        // As the original's `acquire`: the semaphore wait (all commands)
        // orders it; the old contents are not kept.
        VkImageMemoryBarrier2 barrier = {
            sType: VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
            srcStageMask: VK_PIPELINE_STAGE_2_NONE,
            dstStageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
            dstAccessMask: VK_ACCESS_2_MEMORY_READ_BIT | VK_ACCESS_2_MEMORY_WRITE_BIT,
            oldLayout: VK_IMAGE_LAYOUT_UNDEFINED,
            newLayout: VK_IMAGE_LAYOUT_GENERAL,
            srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
            dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
            image: sc.images[image],
            subresourceRange: VkImageSubresourceRange(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1),
        };
        VkDependencyInfo dependency = {
            sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
            imageMemoryBarrierCount: 1,
            pImageMemoryBarriers: &barrier,
        };
        vk.cmdPipelineBarrier2(st(commands).commandBuffer, &dependency);
    }
}

/// The RHI format of a swapchain's `VkFormat`; `undefined` for one it lacks.
Format fromVk(VkFormat format) @safe pure nothrow @nogc
{
    switch (format)
    {
        case VK_FORMAT_B8G8R8A8_UNORM: return Format.bgra8Unorm;
        case VK_FORMAT_B8G8R8A8_SRGB: return Format.bgra8Srgb;
        case VK_FORMAT_R8G8B8A8_UNORM: return Format.rgba8Unorm;
        case VK_FORMAT_R8G8B8A8_SRGB: return Format.rgba8Srgb;
        case VK_FORMAT_A2B10G10R10_UNORM_PACK32: return Format.rgb10a2Unorm;
        case VK_FORMAT_R16G16B16A16_SFLOAT: return Format.rgba16Float;
        default: return Format.undefined;
    }
}

// `P6_TRACE=1`: each step of a frame, on stderr.
private void trace(const(char)* what) nothrow @nogc
{
    static int on = -1;
    if (on < 0) on = getenv("P6_TRACE") !is null;
    if (on) fprintf(stderr, "p6: %s\n", what);
}

// The window system's connection, lent to the driver and taken back.
// (`sparkles:wsi`'s borrow is not `nothrow`; a failure is a failed borrow.)
private Lent borrow(Io)(Io io) nothrow
{
    static if (is(Io == typeof(null)))
        return Lent(true);
    else
    {
        if (io is null) return Lent(true); // the caller holds the borrow
        try
        {
            auto made = io.beginNativeIo();
            return made.hasError ? Lent(false) : Lent(true, made.value);
        }
        catch (Exception)
            return Lent(false);
    }
}

private struct Lent
{
    bool held;
    NativeConnection value; // for `giveBack`, where `borrow` made one
}

/// ditto
private void giveBack(Io)(Io io, in NativeConnection lent) nothrow
{
    static if (!is(Io == typeof(null)))
    {
        if (io is null) return;
        try
            io.endNativeIo(lent);
        catch (Exception) {}
    }
}
