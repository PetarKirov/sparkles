/**
A swapchain, the render target over its images and the frame synchronization
that guards them, driven as one: $(LREF Presenter.rebuild) for a size,
$(LREF presentFrame) for one acquire–record–submit–present.

Every direct-draw program repeated the same two sequences around these three
objects — wait for the frames in flight, recreate, retarget, replace the
per-image semaphores; wait for the slot, acquire, wait for the image, begin,
record, submit, present, advance — with the same rules each time: a
suboptimal acquire is drawn and presented and the swapchain rebuilt after it,
an out-of-date one rebuilds before anything is drawn, the fence is reset only
once the frame will be submitted (`FrameSync`). Here they are written once.

What stays the program's: what a frame records (the `record` callback), what
size it asks for, and when it rebuilds — `presentFrame` reports a stale swapchain and
leaves the rebuild to the caller, who knows the size. So is lending the window
system's connection to the driver, where that needs it (Wayland, AppKit:
`requiresBorrow`): the program makes the borrow (`beginNativeIo`), passes it to
both calls, and ends it after them. Neither begins or ends one, and neither
touches the surface without one that is ready and the surface's own.
*/
module sparkles.vulkan_wsi.presenter;

import core.time : Duration, MonoTime;

import sparkles.base.expected : err;
import sparkles.test_runner.attributes : serial;

import sparkles.vulkan;
import sparkles.vulkan_wsi.commands : CommandPool;
import sparkles.vulkan_wsi.error;
import sparkles.vulkan_wsi.frame : decideAcquire, FrameSync;
import sparkles.vulkan_wsi.swapchain : anyPresentMode, Swapchain, SwapchainResize;
import sparkles.vulkan_wsi.triangle : RenderTarget;
import sparkles.wsi.connection : ConnectionId, NativeConnection, requiresBorrow;
import sparkles.wsi.types : BackendKind;

/// What one $(LREF presentFrame) came to.
struct FrameResult
{
    /// The frame was drawn and the presentation engine queued it. A frame
    /// drawn and submitted whose present came back out of date was not.
    bool presented;
    /// The swapchain no longer matches the surface: rebuild it (`force`)
    /// before the next frame. Set after a suboptimal frame too, which was
    /// still presented.
    bool stale;
    VkResult acquired = VkResult.VK_SUCCESS;  /// what the acquire returned
    VkResult presentResult = VkResult.VK_SUCCESS; /// what the present returned
    /// The id the present carried (`VK_KHR_present_id`); 0 when untagged.
    ulong presentId;
}

/// What a presenter has done, for a run's report.
struct PresentStats
{
    uint framesPresented;   ///
    uint swapchainsBuilt;   ///
    uint acquireSuboptimal; ///
    uint acquireOutOfDate;  ///
    uint presentSuboptimal; ///
    uint presentOutOfDate;  ///
    uint reaps;             /// calls to $(LREF Presenter.reap)
}

/// Where the last frame and the last rebuild spent their time.
struct PresentTiming
{
    Duration waitFrame; /// for the frame slot's previous submit
    Duration acquire;   ///
    Duration record;    /// the `record` callback
    Duration present;   ///
    Duration waitAll;   /// the last rebuild's wait for the frames in flight
    Duration create;    /// the last rebuild's `Swapchain.recreate`
}

/**
Which tagged presents completed (`PRF13` of the profiling specification),
learned without waiting: each present a device with `VK_KHR_present_id` and
`VK_KHR_present_wait` makes carries an id ($(LREF PresentWait.idFor)), and
$(LREF pollCompleted) asks `vkWaitForPresentKHR`, with a zero timeout,
about the oldest ids not yet known complete. A present completes when its
image is shown; ids complete in order, and a present the engine skipped
(mailbox) completes with the next one shown.

The time a present completed is the time a poll first saw it: as fine as the
caller polls, once a frame for $(LREF presentFrame). A rebuilt swapchain's
outstanding ids are dropped — the old one is retired, and ids are per
swapchain.
*/
struct PresentWait
{
    /// The most ids outstanding; past it the oldest is dropped, and it
    /// completes unseen with a newer one.
    enum size_t capacity = 8;

    private ulong[capacity] pending_; // oldest first
    private size_t count_;
    private VkSwapchainKHR swapchain_;
    private bool wait2_; // the swapchain is waited on with `vkWaitForPresent2KHR`
    ulong lastSubmitted; /// the newest id presented
    ulong completed;     /// the newest id known complete; 0 for none
    MonoTime completedAt; /// when a poll first saw `completed`

@safe pure nothrow @nogc:

    /**
    The id the present of frame `frame` carries: `frame + 1` (an id of 0 is
    no id, and a `FrameTimer` numbers frames from 0), or the next after the
    last when that would not increase — ids must, over a swapchain's life.
    */
    ulong idFor(ulong frame) const
        => frame + 1 > lastSubmitted ? frame + 1 : lastSubmitted + 1;

    /// Notes that `id` was presented to `swapchain`; a new swapchain drops
    /// the old one's outstanding ids. `wait2` says the swapchain was created
    /// for `VK_KHR_present_wait2` (`Swapchain.presentId2`, `OPL20` of the
    /// output-latency specification), whose ids are waited on with
    /// `vkWaitForPresent2KHR`.
    void submitted(VkSwapchainKHR swapchain, ulong id, bool wait2 = false)
    {
        if (swapchain !is swapchain_)
        {
            swapchain_ = swapchain;
            count_ = 0;
        }
        wait2_ = wait2;
        if (count_ == capacity)
            dropOldest();
        pending_[count_++] = id;
        lastSubmitted = id;
    }

    /// How many ids are outstanding.
    size_t outstanding() const => count_;

    /// Forgets the outstanding ids and their swapchain (it is retired or
    /// gone: waiting on it is no longer valid).
    void forget()
    {
        count_ = 0;
        swapchain_ = null;
    }

    private void dropOldest()
    {
        foreach (i; 1 .. count_)
            pending_[i - 1] = pending_[i];
        --count_;
    }
}

/**
Blocks until the newest present submitted to `wait`'s swapchain is shown, or
`timeout` passes, then polls (`pollCompleted`), so what completed is stamped
as it was shown. A frame loop the window system does not pace (X11) waits
here before its next frame: it draws a frame a refresh, and each frame is
shown, where mailbox would drop all but the last of a refresh's frames. False
with nothing outstanding, without the commands, on a timeout or an error
(which drops the outstanding ids).
*/
bool waitForNewest(Context, Sink = typeof(null))(ref PresentWait wait, ref Context vk,
    Duration timeout, scope Sink sink = null) @system
{
    if (wait.count_ == 0 || wait.swapchain_ is null || !canWait(wait, vk))
        return false;
    const r = waitOn(wait, vk, wait.lastSubmitted, timeout.total!"nsecs");
    if (r < 0)
    {
        wait.forget();
        return false;
    }
    if (r != VkResult.VK_SUCCESS)
        return false;
    pollCompleted(wait, vk, sink);
    return true;
}

/**
Polls `wait` without blocking: every outstanding id the device reports
complete, oldest first, is passed to `sink(id, at)` (when given) and becomes
`wait.completed`, at `at`, the time this poll saw it. Returns how many
completed. An error — the surface lost, out of date — drops the outstanding
ids; a device without the commands reports none.
*/
size_t pollCompleted(Context, Sink = typeof(null))(ref PresentWait wait, ref Context vk,
    scope Sink sink = null) @system
{
    size_t done;
    while (wait.count_ > 0 && wait.swapchain_ !is null)
    {
        const id = wait.pending_[0];
        const r = !canWait(wait, vk) ? VkResult.VK_TIMEOUT : waitOn(wait, vk, id, 0);
        if (r == VkResult.VK_TIMEOUT || r == VkResult.VK_NOT_READY)
            break;
        if (r < 0)
        {
            wait.forget();
            break;
        }
        const at = MonoTime.currTime;
        wait.dropOldest();
        wait.completed = id;
        wait.completedAt = at;
        ++done;
        static if (!is(Sink == typeof(null)))
            sink(id, at);
    }
    return done;
}

// Whether `vk` has the command `wait`'s swapchain is waited on with.
private bool canWait(Context)(ref PresentWait wait, ref Context vk)
{
    if (wait.wait2_)
    {
        static if (is(typeof(vk.device.waitForPresent2KHR)))
            return vk.device.waitForPresent2KHR !is null;
        else
            return false;
    }
    return vk.device.waitForPresentKHR !is null;
}

// Waits up to `timeout` nanoseconds for present `id` of `wait`'s swapchain,
// through present wait 2 where the swapchain was created for it.
private VkResult waitOn(Context)(ref PresentWait wait, ref Context vk, ulong id, ulong timeout)
    @system
{
    static if (is(typeof(vk.device.waitForPresent2KHR)))
        if (wait.wait2_)
        {
            auto info = vkInfo(VkPresentWait2InfoKHR(presentId: id, timeout: timeout));
            return vk.device.waitForPresent2KHR(vk.device.device, wait.swapchain_, &info);
        }
    return vk.device.waitForPresentKHR(vk.device.device, wait.swapchain_, id, timeout);
}

/// ditto
struct Presenter
{
    Swapchain swapchain; ///
    RenderTarget target; /// the views (and, without dynamic rendering, the pass and framebuffers)
    FrameSync sync;      ///
    PresentStats stats;  ///
    PresentTiming timing; ///
    /// The tagged presents and which completed, where the device has
    /// `VK_KHR_present_wait` (`VulkanDevice.presentWait`).
    PresentWait presentWait;

    // A rebuild replaced the swapchain and did not get to the end.
    private bool _unfinished;

    @disable this(this);

    /// Whether there is a swapchain with an area to draw, and all that
    /// drawing into it takes. Not after a $(LREF rebuild) that failed part
    /// way, until one succeeds.
    bool ready() const @safe pure nothrow @nogc
        => !_unfinished && swapchain.handle !is null && swapchain.extent.width > 0
            && swapchain.extent.height > 0;

    /**
    Builds the swapchain for `size`, or rebuilds it: `Swapchain.recreate`
    decides (`paused` for a zero size, `unchanged` when it already fits,
    unless `force`), and only a rebuild retargets the views and replaces the
    per-image semaphores — the old ones may still be waited on by a present,
    so they are retired, for $(LREF reap). Waits for the frames in flight
    first, never for the device.

    One that fails may have replaced the swapchain and not what belongs to it.
    The next call then rebuilds, `force` or not.

    `borrow` is the program's, as in $(LREF presentFrame). Without it nothing
    happens but the error `PresentationFault.notLent`.
    */
    PresentationResult!SwapchainResize rebuild(Context, Size)(ref Context vk,
        in Size size, bool force = false, in Size minAlloc = Size.init,
        VkPresentModeKHR presentMode = anyPresentMode, bool growOnly = false,
        in NativeConnection borrow = NativeConnection.init) @system
    {
        if (!isLent(vk, borrow))
            return presentationErr!SwapchainResize(PresentationFault.notLent, notLent);
        auto started = MonoTime.currTime;
        auto settled = sync.settle(vk);
        if (settled.hasError)
            return presentationErr!SwapchainResize("vkQueueSubmit", settled.error);
        auto waited = sync.waitAll(vk);
        timing.waitAll = MonoTime.currTime - started;
        if (waited.hasError)
            return presentationErr!SwapchainResize("vkWaitForFences", waited.error);

        started = MonoTime.currTime;
        const before = swapchain.handle;
        auto updated = Swapchain.recreate(swapchain, vk, size, force || _unfinished, minAlloc,
            presentMode, growOnly);
        if (swapchain.handle !is before)
            _unfinished = true;
        timing.create = MonoTime.currTime - started;
        if (updated.hasError)
            return updated;
        if (updated.value != SwapchainResize.rebuilt)
            return updated;

        auto retargeted = target.views.length == 0
            ? RenderTarget.create(target, vk, swapchain)
            : target.rebind(vk, swapchain);
        if (retargeted.hasError)
            return err!SwapchainResize(retargeted.error);
        auto synced = sync.setImages(vk, cast(uint) swapchain.images.length);
        if (synced.hasError)
            return err!SwapchainResize(synced.error);
        _unfinished = false;
        ++stats.swapchainsBuilt;
        // The old swapchain is retired: its presents are not waited on.
        presentWait.forget();
        return updated;
    }

    /// Whether a rebuild left semaphores or a swapchain for $(LREF reap).
    bool hasRetired() const @safe pure nothrow @nogc
        => sync.hasRetired || swapchain.hasRetired;

    /**
    Destroys retired resources whose epoch has a completed image-reacquisition
    proof. A rendered-frame count is insufficient: if resize replaces every
    swapchain before reacquisition, resources remain retained until a later
    swapchain completes a present and returns one of its images.
    */
    void reap(Context)(ref Context vk) @system nothrow
    {
        if (!sync.presentationCompletionKnown) return;
        sync.reapThrough(vk, sync.completedPresentEpoch);
        swapchain.reapThrough(vk, sync.completedPresentEpoch);
        ++stats.reaps;
    }

    /// Destroys the three, the device idle.
    void destroy(Context)(ref Context vk) @system nothrow
    {
        presentWait.forget();
        sync.destroy(vk);
        target.destroy(vk);
        swapchain.destroy(vk);
        sync = FrameSync.init;
        target = RenderTarget.init;
        swapchain = Swapchain.init;
        _unfinished = false;
    }
}

private enum notLent = "the window system's connection is not lent to this surface: "
    ~ "pass the borrow that `beginNativeIo` made";

// Whether the driver may use the connection of `vk`'s surface now: `borrow` is
// ready and that connection's own, or the window system lends nothing and the
// program passed nothing. A context that does not say which window system its
// surface is on (SDL's) needs no borrow.
private bool isLent(Context)(ref Context vk, in NativeConnection borrow)
{
    static if (is(typeof(vk.backend) : BackendKind))
    {
        if (!requiresBorrow(vk.backend) && !borrow.id.valid)
            return true;
        static if (is(typeof(vk.connection) : ConnectionId))
            return borrow.readyFor(vk.connection);
        else
            return borrow.ready && borrow.id.backend == vk.backend;
    }
    else
        return true;
}

/**
One frame of `presenter`: wait for the slot, acquire an image, wait for whatever still
draws into it, then `record(image)` into `pool`'s buffer for the slot
(`sync.frame`), submit it and present.

With `block` false nothing waits: a slot still in use or no image ready
is a frame not drawn (`presented` false, no error) — what a frame drawn
from inside a window system's dispatch needs. An out-of-date acquire
draws nothing and reports `stale`; a suboptimal one is drawn, presented
and reported `stale`.

Where the device has `VK_KHR_present_wait` (`vk.presentWait`), the present
carries `presenter.presentWait.idFor(frame)` — `frame + 1` for a program's
frame numbers from 0 — reported as `presentId`, and every frame then polls,
without waiting, which presents completed (`presenter.presentWait`).

`borrow` is the program's, where the surface's window system needs one
(`requiresBorrow`), held from before this call until after it: acquiring and
presenting use the connection, and so does the poll. Without the borrow of the
surface's own connection, a frame that could be drawn is the error
`PresentationFault.notLent` instead, and nothing else happens. A window system
that lends nothing needs none; the token that it gives out (`connection`) may
be passed, and is then checked the same way.

$(B When `record` fails), or ends the borrow, or closes the window system whose
token was passed, the frame is not presented and the error says why. Its slot
is submitted all the same (empty, if `record` failed), so later calls do not
wait for it. Its image stays acquired, though, so $(B the program rebuilds
next): `Presenter.rebuild` with `force`, once it has a borrow again. Going on
without that runs out of images.

$(B When `vkQueueSubmit` fails), of that empty submit too, its error is the one
returned; after a failed `record` the text has both. The answer is the same
rebuild. Every later call submits the slot again before it waits for it, and
returns the error at once while that fails.

A `record` that closes the window system has to destroy the presenter and the
surface first, as anywhere else. Nothing of theirs is then touched again, and
the error is `record`'s own or `PresentationFault.recording`.
*/
PresentationResult!FrameResult presentFrame(alias record, Context)(
    ref Presenter presenter, ref Context vk, ref CommandPool pool, bool block = true,
    in NativeConnection borrow = NativeConnection.init, ulong frame = 0) @system
{
    with (presenter)
    {
        FrameResult result;
        timing.waitFrame = timing.acquire = timing.record = timing.present = Duration.zero;
        if (!ready)
            return presentationOk(result);
        if (!isLent(vk, borrow))
            return presentationErr!FrameResult(PresentationFault.notLent, notLent);

        auto started = MonoTime.currTime;
        // First, by itself: a submit that fails again is not the wait failing.
        auto settled = sync.settle(vk);
        if (settled.hasError)
            return presentationErr!FrameResult("vkQueueSubmit", settled.error);
        // Not `waitForFrame` when nothing may wait: its result counts
        // `VK_TIMEOUT` as success, as Vulkan counts every non-negative code,
        // and a slot still in flight must not be acquired, reset or re-recorded.
        VkResult waited = VkResult.VK_SUCCESS;
        if (block)
        {
            auto slot = sync.waitForFrame(vk);
            if (slot.hasError)
                waited = slot.error;
        }
        else
            waited = waitWithoutBlocking(vk, sync);
        timing.waitFrame = MonoTime.currTime - started;
        if (waited == VkResult.VK_TIMEOUT)
            return presentationOk(result);
        if (waited < 0)
            return presentationErr!FrameResult("vkWaitForFences", waited);

        uint image;
        started = MonoTime.currTime;
        result.acquired = vk.device.acquireNextImageKHR(vk.device.device, swapchain.handle,
            block ? ulong.max : 0, sync.imageAvailable, null, &image);
        timing.acquire = MonoTime.currTime - started;
        if (result.acquired == VkResult.VK_SUBOPTIMAL_KHR)
            ++stats.acquireSuboptimal;
        else if (result.acquired == VkResult.VK_ERROR_OUT_OF_DATE_KHR)
            ++stats.acquireOutOfDate;
        const decision = decideAcquire(result.acquired);
        if (decision.failed)
            return presentationErr!FrameResult("vkAcquireNextImageKHR", result.acquired);
        result.stale = decision.recreate;
        if (!decision.proceed)
            return presentationOk(result);

        auto held = sync.waitForImage(vk, image);
        if (held.hasError)
            return presentationErr!FrameResult("vkWaitForFences (image)", held.error);
        auto begun = sync.beginFrame(vk, image);
        if (begun.hasError)
            return presentationErr!FrameResult("vkResetFences", begun.error);

        const drawnInto = swapchain.handle;
        started = MonoTime.currTime;
        auto recorded = record(image);
        timing.record = MonoTime.currTime - started;
        // `record` runs the program's code, which may have destroyed what the
        // frame was for. Nothing waits for its slot then.
        const gone = swapchain.handle !is drawnInto;
        if (recorded.hasError)
        {
            // The acquire's semaphore and the slot's fence are owed a submit,
            // and the command buffer may not be fit for one.
            if (!gone)
            {
                auto freed = sync.submitNothing(vk, image);
                if (freed.hasError)
                {
                    static if (is(typeof(recorded.error) : PresentationError))
                        string why = recorded.error.message;
                    else
                        string why = recorded.error;
                    return presentationErr!FrameResult(
                        "after `record` failed (" ~ why ~ "): vkQueueSubmit", freed.error);
                }
                sync.advance();
            }
            static if (is(typeof(recorded.error) : PresentationError))
                return err!FrameResult(recorded.error);
            else
                return presentationErr!FrameResult(PresentationFault.recording, recorded.error);
        }
        if (gone)
            return presentationErr!FrameResult(PresentationFault.recording,
                "`record` destroyed the swapchain it drew into");
        auto submitted = sync.submit(vk, pool.buffers[sync.frame], image);
        if (submitted.hasError)
            return presentationErr!FrameResult("vkQueueSubmit", submitted.error);
        // Only the present needs the connection, which `record` may have
        // ended or closed: the work is in, and the present is left out.
        if (!isLent(vk, borrow))
        {
            sync.advance();
            return presentationErr!FrameResult(PresentationFault.notLent, notLent);
        }

        started = MonoTime.currTime;
        const tagged = canWaitForPresent(vk, swapchain.presentId2);
        const presentId = tagged ? presentWait.idFor(frame) : 0;
        swapchain.epoch = ++sync.epoch;
        auto shown = swapchain.present(vk, image, sync.renderFinished(image), presentId);
        timing.present = MonoTime.currTime - started;
        static if (is(typeof(vk.presentWait) : bool))
        {
            if (tagged)
            {
                if (!shown.hasError)
                {
                    presentWait.submitted(swapchain.handle, presentId, swapchain.presentId2);
                    result.presentId = presentId;
                }
                presentWait.pollCompleted(vk);
            }
        }
        // The slot's submit went in either way, so the slot moves on; the
        // frame is presented only if the engine queued it.
        sync.advance();
        result.presentResult = shown.hasError ? shown.error : shown.value;
        if (result.presentResult == VkResult.VK_SUBOPTIMAL_KHR)
            ++stats.presentSuboptimal;
        else if (result.presentResult == VkResult.VK_ERROR_OUT_OF_DATE_KHR)
            ++stats.presentOutOfDate;
        if (shown.hasError && !Swapchain.needsRecreation(shown.error))
            return presentationErr!FrameResult("vkQueuePresentKHR", shown.error);
        if (!shown.hasError)
        {
            sync.notePresent(image);
            result.presented = true;
            ++stats.framesPresented;
        }
        result.stale |= Swapchain.needsRecreation(result.presentResult);
        return presentationOk(result);
    }
}

///
@("vulkan_wsi.presenter.startsEmpty")
@safe pure nothrow @nogc unittest
{
    // Nothing to draw into and nothing to reap until the first rebuild; a
    // frame not drawn says so without a result to read.
    Presenter p;
    assert(!p.ready && !p.hasRetired);
    assert(p.stats == PresentStats.init);
    const FrameResult none;
    assert(!none.presented && !none.stale && none.acquired == VkResult.VK_SUCCESS);
}

// Whether `vk`'s device tags presents and waits on them (`VulkanDevice.presentWait`),
// or, on a swapchain created for them (`id2`), through present ids and waits 2.
private bool canWaitForPresent(Context)(ref Context vk, bool id2)
{
    static if (is(typeof(vk.presentWait) : bool))
    {
        static if (is(typeof(vk.device.waitForPresent2KHR)))
            if (id2)
                return vk.device.waitForPresent2KHR !is null;
        return vk.presentWait && vk.device.waitForPresentKHR !is null;
    }
    else
        return false;
}

// The frame slot's fence, polled: `VK_TIMEOUT` while its submit still runs.
private VkResult waitWithoutBlocking(Context)(ref Context vk, ref FrameSync sync) @system
{
    auto fence = sync.inFlight;
    const result = vk.device.waitForFences(vk.device.device, 1, &fence, VK_TRUE, 0);
    if (result == VkResult.VK_SUCCESS) sync.frameCompleted(sync.frame);
    return result;
}

version (unittest)
{
    // A device that answers only what a frame asks: the fence wait and the
    // acquire return what the test sets, and every call is counted. The
    // state is thread-local: tests on different runner threads keep their own.
    private VkResult fenceAnswer, acquireAnswer, presentAnswer;
    private size_t acquires, resets, submits;

    private extern (C) nothrow
    {
        VkResult fakeWait(VkDevice, uint, const(VkFence)*, VkBool32, ulong) => fenceAnswer;
        VkResult fakeAcquire(VkDevice, VkSwapchainKHR, ulong, VkSemaphore, VkFence, uint* image)
        {
            ++acquires;
            *image = 0;
            return acquireAnswer;
        }
        VkResult fakeReset(VkDevice, uint, const(VkFence)*) { ++resets; return VkResult.VK_SUCCESS; }
        VkResult fakeFence(VkDevice, const(VkFenceCreateInfo)*, const(VkAllocationCallbacks)*, VkFence* f)
        {
            *f = cast(VkFence) cast(void*) 0x10;
            return VkResult.VK_SUCCESS;
        }
        VkResult fakeSemaphore(VkDevice, const(VkSemaphoreCreateInfo)*, const(VkAllocationCallbacks)*,
            VkSemaphore* s)
        {
            *s = cast(VkSemaphore) cast(void*) 0x20;
            return VkResult.VK_SUCCESS;
        }
        void fakeDestroyFence(VkDevice, VkFence, const(VkAllocationCallbacks)*) {}
        void fakeDestroySemaphore(VkDevice, VkSemaphore, const(VkAllocationCallbacks)*) {}
        VkResult fakeSubmit(VkQueue, uint, const(VkSubmitInfo)*, VkFence) { ++submits; return VkResult.VK_SUCCESS; }
        VkResult fakeIdle(VkQueue) => VkResult.VK_SUCCESS;
        VkResult fakePresent(VkQueue, const(VkPresentInfoKHR)* info)
        {
            // The id a tagged present carries, chained as `VkPresentIdKHR`.
            auto tag = cast(const(VkPresentIdKHR)*) info.pNext;
            presentedId = tag is null ? 0 : tag.pPresentIds[0];
            return presentAnswer;
        }
        // Complete up to `shownUpTo`; `waitAnswer` overrides when set.
        VkResult fakeWaitForPresent(VkDevice, VkSwapchainKHR, ulong id, ulong timeout)
        {
            ++presentWaits;
            if (timeout != 0)
                lastBlockingTimeout = timeout;
            if (waitAnswer != VkResult.VK_SUCCESS)
                return waitAnswer;
            return id <= shownUpTo ? VkResult.VK_SUCCESS : VkResult.VK_TIMEOUT;
        }
        // The same through present wait 2, counted apart.
        VkResult fakeWaitForPresent2(VkDevice, VkSwapchainKHR, const(VkPresentWait2InfoKHR)* info)
        {
            ++presentWaits2;
            if (info.timeout != 0)
                lastBlockingTimeout = info.timeout;
            return info.presentId <= shownUpTo ? VkResult.VK_SUCCESS : VkResult.VK_TIMEOUT;
        }
    }
    private size_t presentWaits2;
    private ulong presentedId, shownUpTo;
    private size_t presentWaits;
    private ulong lastBlockingTimeout; // nanoseconds; 0 while only polls ran
    private VkResult waitAnswer;

    private struct FrameDevice
    {
        VkDevice device = cast(VkDevice) cast(void*) 1;
        typeof(&fakeWait) waitForFences = &fakeWait;
        typeof(&fakeAcquire) acquireNextImageKHR = &fakeAcquire;
        typeof(&fakeReset) resetFences = &fakeReset;
        typeof(&fakeFence) createFence = &fakeFence;
        typeof(&fakeSemaphore) createSemaphore = &fakeSemaphore;
        typeof(&fakeDestroyFence) destroyFence = &fakeDestroyFence;
        typeof(&fakeDestroySemaphore) destroySemaphore = &fakeDestroySemaphore;
        typeof(&fakeSubmit) queueSubmit = &fakeSubmit;
        typeof(&fakeIdle) queueWaitIdle = &fakeIdle;
        typeof(&fakePresent) queuePresentKHR = &fakePresent;
        typeof(&fakeWaitForPresent) waitForPresentKHR = &fakeWaitForPresent;
        typeof(&fakeWaitForPresent2) waitForPresent2KHR = &fakeWaitForPresent2;
    }

    private struct FrameVk
    {
        FrameDevice device;
        VkQueue queue = cast(VkQueue) cast(void*) 2;
        bool presentWait; // as `VulkanDevice.presentWait`
    }

    // A presenter with a swapchain of one image and two frame slots.
    private void readyPresenter(ref Presenter p, ref FrameVk vk, ref CommandPool pool)
    {
        assert(!FrameSync.create(p.sync, vk, 2).hasError);
        p.swapchain.handle = cast(VkSwapchainKHR) cast(void*) 0x30;
        p.swapchain.extent = VkExtent2D(64, 64);
        pool.buffers = [cast(VkCommandBuffer) cast(void*) 0x40, cast(VkCommandBuffer) cast(void*) 0x41];
    }
}

@("vulkan_wsi.presenter.aBusySlotIsNotDrawnWithoutBlocking")
@system unittest
{
    // `VK_TIMEOUT` is a success to `check`, so a frame that may not wait has
    // to see the fence's own answer: while the slot's submit still runs, it
    // must not acquire, reset the fence or record.
    FrameVk vk;
    Presenter p;
    assert(!FrameSync.create(p.sync, vk, 2).hasError);
    p.swapchain.handle = cast(VkSwapchainKHR) cast(void*) 0x30;
    p.swapchain.extent = VkExtent2D(64, 64);
    CommandPool pool;
    pool.buffers = [cast(VkCommandBuffer) cast(void*) 0x40, cast(VkCommandBuffer) cast(void*) 0x41];
    size_t recorded;
    auto record(uint) { ++recorded; return presentationOk(); }

    fenceAnswer = VkResult.VK_TIMEOUT;
    acquires = resets = submits = 0;
    auto busy = p.presentFrame!record(vk, pool, false);
    assert(!busy.hasError && !busy.value.presented && !busy.value.stale);
    assert(acquires == 0 && resets == 0 && recorded == 0, "a busy slot is left alone");

    // An out-of-date acquire draws nothing and says to rebuild.
    fenceAnswer = VkResult.VK_SUCCESS;
    acquireAnswer = VkResult.VK_ERROR_OUT_OF_DATE_KHR;
    auto stale = p.presentFrame!record(vk, pool, false);
    assert(!stale.hasError && !stale.value.presented && stale.value.stale);
    assert(acquires == 1 && resets == 0 && recorded == 0);

    // A suboptimal one is drawn and presented, and then says to rebuild.
    acquireAnswer = VkResult.VK_SUBOPTIMAL_KHR;
    auto shown = p.presentFrame!record(vk, pool);
    assert(!shown.hasError && shown.value.presented && shown.value.stale);
    assert(resets == 1 && recorded == 1 && submits == 1 && p.stats.framesPresented == 1);

    // A present the engine rejects as out of date queued nothing: the frame
    // was drawn and submitted, but not presented, and the swapchain is stale.
    acquireAnswer = VkResult.VK_SUCCESS;
    presentAnswer = VkResult.VK_ERROR_OUT_OF_DATE_KHR;
    auto rejected = p.presentFrame!record(vk, pool);
    assert(!rejected.hasError && !rejected.value.presented && rejected.value.stale);
    assert(submits == 2 && p.stats.framesPresented == 1 && p.stats.presentOutOfDate == 1);
    presentAnswer = VkResult.VK_SUCCESS;
}

version (unittest)
{
    // Fences that behave, and submits that can fail: a reset takes the signal
    // away, a submit gives it back at once, and a wait without a limit for a
    // fence that nobody will signal is reported instead of made.
    private bool[void*] unsignalledFences;
    private bool wouldHang;
    private size_t submitsToFail, fencesMade;

    private extern (C) nothrow
    {
        VkResult tellingWait(VkDevice, uint count, const(VkFence)* fences, VkBool32, ulong timeout)
        {
            foreach (fence; fences[0 .. count])
                if (cast(void*) fence in unsignalledFences)
                {
                    wouldHang |= timeout == ulong.max;
                    return VkResult.VK_TIMEOUT;
                }
            return VkResult.VK_SUCCESS;
        }
        VkResult tellingReset(VkDevice, uint count, const(VkFence)* fences)
        {
            foreach (fence; fences[0 .. count])
                unsignalledFences[cast(void*) fence] = true;
            return VkResult.VK_SUCCESS;
        }
        VkResult failingSubmit(VkQueue, uint, const(VkSubmitInfo)* info, VkFence fence)
        {
            assert(info.waitSemaphoreCount == 1, "the acquire's semaphore is waited for");
            ++submits;
            if (submitsToFail)
            {
                --submitsToFail;
                return VkResult.VK_ERROR_OUT_OF_HOST_MEMORY;
            }
            unsignalledFences.remove(cast(void*) fence);
            return VkResult.VK_SUCCESS;
        }
        VkResult ownFence(VkDevice, const(VkFenceCreateInfo)*, const(VkAllocationCallbacks)*, VkFence* f)
        {
            *f = cast(VkFence) cast(void*) (0x1000 + ++fencesMade);
            return VkResult.VK_SUCCESS;
        }
    }

    private FrameVk failingSubmitVk()
    {
        FrameVk vk;
        vk.device.waitForFences = &tellingWait;
        vk.device.resetFences = &tellingReset;
        vk.device.queueSubmit = &failingSubmit;
        vk.device.createFence = &ownFence;
        unsignalledFences = null;
        wouldHang = false;
        submitsToFail = submits = 0;
        fenceAnswer = acquireAnswer = presentAnswer = waitAnswer = VkResult.VK_SUCCESS;
        return vk;
    }
}

@("vulkan_wsi.presenter.aSubmitThatFailsMakesNobodyWait")
@system unittest
{
    import std.algorithm.searching : canFind, startsWith;

    // No memory for a frame's submit: nothing signals its slot's fence, and
    // the next call would wait for it for ever. It submits the slot again
    // instead, and fails at once while that fails too.
    FrameVk vk = failingSubmitVk();
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk, pool);
    auto record(uint) => presentationOk();

    submitsToFail = 1;
    auto failed = p.presentFrame!record(vk, pool);
    assert(failed.error.result == VkResult.VK_ERROR_OUT_OF_HOST_MEMORY && submits == 1);
    foreach (_; 0 .. 4) // the slots in turn, twice each
        assert(p.presentFrame!record(vk, pool).value.presented);
    assert(!wouldHang && submits == 1 + 1 + 4);

    submitsToFail = 4;
    assert(p.presentFrame!record(vk, pool).hasError);
    auto still = p.presentFrame!record(vk, pool);
    assert(still.error.result == VkResult.VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(still.error.message.startsWith("vkQueueSubmit"));
    assert(p.sync.waitAll(vk).error == VkResult.VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(p.sync.finishedWithin(vk, 0).error == VkResult.VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(submitsToFail == 0 && !wouldHang);
    assert(!p.sync.waitAll(vk).hasError && !wouldHang && unsignalledFences.length == 0);

    // The same for the empty submit after a `record` that failed, whose error
    // does not hide that one.
    auto fails(uint) => err!void("no glyphs");
    submitsToFail = 1;
    auto both = p.presentFrame!fails(vk, pool).error;
    assert(both.fault == PresentationFault.nativeCall
        && both.result == VkResult.VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(both.message.canFind("no glyphs") && both.message.canFind("vkQueueSubmit"));
    assert(!p.sync.waitAll(vk).hasError && !wouldHang && unsignalledFences.length == 0);
}

version (unittest)
{
    // A device that makes objects until it runs out, each with a number of its
    // own, and knows which of them are alive; and a surface for it.
    private size_t objectsLeft, objectsMade;
    private bool[512] objectAlive;

    private extern (C) VkResult makeObject(Info, Handle)(VkDevice, const(Info)*,
        const(VkAllocationCallbacks)*, Handle* made) nothrow @nogc
    {
        if (objectsLeft == 0)
            return VkResult.VK_ERROR_OUT_OF_DEVICE_MEMORY;
        --objectsLeft;
        objectAlive[++objectsMade] = true;
        *made = cast(Handle) cast(void*) objectsMade;
        return VkResult.VK_SUCCESS;
    }

    private extern (C) void destroyObject(Handle)(VkDevice, Handle object,
        const(VkAllocationCallbacks)*) nothrow @nogc
    {
        assert(objectAlive[cast(size_t) cast(void*) object], "destroyed twice");
        objectAlive[cast(size_t) cast(void*) object] = false;
    }

    private extern (C) nothrow @nogc
    {
        VkResult roomyCaps(VkPhysicalDevice, VkSurfaceKHR, VkSurfaceCapabilitiesKHR* caps)
        {
            *caps = VkSurfaceCapabilitiesKHR.init;
            caps.minImageCount = 2;
            caps.currentExtent = VkExtent2D(64, 64);
            caps.minImageExtent = VkExtent2D(1, 1);
            caps.maxImageExtent = VkExtent2D(4096, 4096);
            return VkResult.VK_SUCCESS;
        }
        VkResult oneFormat(VkPhysicalDevice, VkSurfaceKHR, uint* count, VkSurfaceFormatKHR* items)
        {
            if (items !is null)
                items[0] = VkSurfaceFormatKHR(VkFormat.VK_FORMAT_B8G8R8A8_UNORM,
                    VkColorSpaceKHR.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR);
            *count = 1;
            return VkResult.VK_SUCCESS;
        }
        VkResult oneMode(VkPhysicalDevice, VkSurfaceKHR, uint* count, VkPresentModeKHR* items)
        {
            if (items !is null)
                items[0] = VkPresentModeKHR.VK_PRESENT_MODE_FIFO_KHR;
            *count = 1;
            return VkResult.VK_SUCCESS;
        }
        VkResult twoImages(VkDevice, VkSwapchainKHR, uint* count, VkImage* items)
        {
            if (items !is null)
                items[0 .. 2] = cast(VkImage) cast(void*) 0x10;
            *count = 2;
            return VkResult.VK_SUCCESS;
        }
    }

    private struct ScarceVk
    {
        InstanceCommands instance;
        DeviceCommands device;
        VkPhysicalDevice physicalDevice;
        VkSurfaceKHR surface;
        VkQueue queue = cast(VkQueue) cast(void*) 2;
        bool dynamicRendering;
    }

    private ScarceVk scarceVk()
    {
        ScarceVk vk;
        with (vk.instance)
        {
            getPhysicalDeviceSurfaceCapabilitiesKHR = &roomyCaps;
            getPhysicalDeviceSurfaceFormatsKHR = &oneFormat;
            getPhysicalDeviceSurfacePresentModesKHR = &oneMode;
        }
        // The fakes of the tests above allocate nothing, which their types do not say.
        with (vk.device)
        {
            device = cast(VkDevice) cast(void*) 1;
            getSwapchainImagesKHR = &twoImages;
            createSwapchainKHR = &makeObject!(VkSwapchainCreateInfoKHR, VkSwapchainKHR);
            createRenderPass = &makeObject!(VkRenderPassCreateInfo, VkRenderPass);
            createImageView = &makeObject!(VkImageViewCreateInfo, VkImageView);
            createFramebuffer = &makeObject!(VkFramebufferCreateInfo, VkFramebuffer);
            createSemaphore = &makeObject!(VkSemaphoreCreateInfo, VkSemaphore);
            createFence = &makeObject!(VkFenceCreateInfo, VkFence);
            destroySwapchainKHR = &destroyObject!VkSwapchainKHR;
            destroyRenderPass = &destroyObject!VkRenderPass;
            destroyImageView = &destroyObject!VkImageView;
            destroyFramebuffer = &destroyObject!VkFramebuffer;
            destroySemaphore = &destroyObject!VkSemaphore;
            destroyFence = &destroyObject!VkFence;
            waitForFences = cast(typeof(waitForFences)) &fakeWait;
            resetFences = cast(typeof(resetFences)) &fakeReset;
            queueSubmit = cast(typeof(queueSubmit)) &fakeSubmit;
            queueWaitIdle = cast(typeof(queueWaitIdle)) &fakeIdle;
            acquireNextImageKHR = cast(typeof(acquireNextImageKHR)) &fakeAcquire;
            queuePresentKHR = cast(typeof(queuePresentKHR)) &fakePresent;
        }
        fenceAnswer = acquireAnswer = presentAnswer = VkResult.VK_SUCCESS;
        objectsMade = 0;
        objectAlive[] = false;
        return vk;
    }
}

@("vulkan_wsi.presenter.aRebuildThatFailsPartWayIsRepairedByTheNext")
@system unittest
{
    import std.algorithm.searching : canFind;
    import sparkles.wsi.types : PhysicalSize;

    // The first build and a rebuild, each run out of memory at every object
    // they make in turn. Until a rebuild gets to its end nothing is drawn;
    // the next one needs no `force`, and nothing is lost on the way.
    const size = PhysicalSize(64, 64);
    auto record(uint) => presentationOk();
    CommandPool pool;
    pool.buffers = [cast(VkCommandBuffer) cast(void*) 0x40, cast(VkCommandBuffer) cast(void*) 0x41];
    foreach (dynamic; [false, true])
        foreach (again; [false, true])
        {
            size_t failures;
            for (bool failed = true; failed; ++failures)
            {
                auto vk = scarceVk();
                vk.dynamicRendering = dynamic;
                Presenter p;
                objectsLeft = size_t.max;
                if (again)
                    assert(!p.rebuild(vk, size).hasError && p.ready);
                objectsLeft = failures;
                failed = p.rebuild(vk, size, again).hasError;
                assert(p.ready == !failed);
                assert(p.presentFrame!record(vk, pool).value.presented == !failed);

                objectsLeft = size_t.max;
                assert(!p.rebuild(vk, size).hasError && p.ready);
                assert(p.presentFrame!record(vk, pool).value.presented);
                p.destroy(vk);
                assert(!objectAlive[].canFind(true), "an object was lost");
            }
            // Each fails once: the swapchain, a view and a semaphore for each
            // image, and without dynamic rendering a framebuffer; at first a
            // render pass and two semaphores and fences for the frames too.
            assert(failures - 1 == 5 + (dynamic ? 0 : 2) + (again ? 0 : 4 + (dynamic ? 0 : 1)));
        }
}

@("vulkan_wsi.presenter.aRecorderFailsWithWordsOrWithANativeResult")
@system unittest
{
    import sparkles.base.expected : err;

    FrameVk vk;
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk, pool);
    fenceAnswer = acquireAnswer = presentAnswer = VkResult.VK_SUCCESS;

    auto words(uint) => err!void("no glyphs");
    auto said = p.presentFrame!words(vk, pool);
    assert(said.error.fault == PresentationFault.recording && said.error.message == "no glyphs");

    auto native(uint) => presentationErr!void("vkBeginCommandBuffer", VkResult.VK_ERROR_DEVICE_LOST);
    auto lost = p.presentFrame!native(vk, pool);
    assert(lost.error.fault == PresentationFault.nativeCall
        && lost.error.result == VkResult.VK_ERROR_DEVICE_LOST);
}

@("vulkan_wsi.presenter.presentsCarryIdsAndCompleteWithoutWaiting")
@system unittest
{
    // `PRF13`: with `VK_KHR_present_wait`, each present carries its frame's
    // number + 1, and every frame polls — with a zero timeout — which
    // presents completed, oldest first, stamping when it first saw each.
    FrameVk vk;
    vk.presentWait = true;
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk, pool);
    auto record(uint) => presentationOk();
    fenceAnswer = acquireAnswer = presentAnswer = waitAnswer = VkResult.VK_SUCCESS;
    shownUpTo = presentWaits = 0;

    auto first = p.presentFrame!record(vk, pool, true, NativeConnection.init, 0);
    assert(!first.hasError && first.value.presented && first.value.presentId == 1);
    assert(presentedId == 1 && p.presentWait.completed == 0 && p.presentWait.outstanding == 1);

    // Frame 5 is shown before the poll that follows its present: both ids
    // complete at once, and only the newest is the one to read.
    shownUpTo = 6;
    const before = MonoTime.currTime;
    auto sixth = p.presentFrame!record(vk, pool, true, NativeConnection.init, 5);
    assert(sixth.value.presentId == 6 && presentedId == 6);
    assert(p.presentWait.completed == 6 && p.presentWait.outstanding == 0);
    assert(p.presentWait.completedAt >= before);

    // A frame number that would not increase still gets an increasing id.
    auto again = p.presentFrame!record(vk, pool, true, NativeConnection.init, 2);
    assert(again.value.presentId == 7 && p.presentWait.outstanding == 1);

    // Polled directly, with a sink: nothing new until it is shown.
    ulong[4] seen;
    size_t count;
    void sink(ulong id, MonoTime) { seen[count++] = id; }
    assert(p.presentWait.pollCompleted(vk, &sink) == 0);
    shownUpTo = 7;
    assert(p.presentWait.pollCompleted(vk, &sink) == 1 && seen[0] == 7 && count == 1);

    // A lost surface drops what is outstanding; a rebuilt swapchain too.
    p.presentFrame!record(vk, pool, true, NativeConnection.init, 10);
    waitAnswer = VkResult.VK_ERROR_SURFACE_LOST_KHR;
    assert(p.presentWait.pollCompleted(vk) == 0 && p.presentWait.outstanding == 0);
    waitAnswer = VkResult.VK_SUCCESS;
    p.presentWait.submitted(cast(VkSwapchainKHR) cast(void*) 0x30, 12);
    p.presentWait.submitted(cast(VkSwapchainKHR) cast(void*) 0x31, 13);
    assert(p.presentWait.outstanding == 1 && p.presentWait.lastSubmitted == 13);

    // Past capacity the oldest is dropped, to complete with a newer one.
    foreach (id; 14 .. 14 + PresentWait.capacity + 2)
        p.presentWait.submitted(cast(VkSwapchainKHR) cast(void*) 0x31, id);
    assert(p.presentWait.outstanding == PresentWait.capacity);

    // Without the feature a present carries no id and nothing is polled.
    vk.presentWait = false;
    const polls = presentWaits;
    auto plain = p.presentFrame!record(vk, pool);
    assert(plain.value.presented && plain.value.presentId == 0 && presentedId == 0);
    assert(presentWaits == polls);
    assert(lastBlockingTimeout == 0, "a poll never waits");
}

@("vulkan_wsi.presenter.waitsForTheNewestToBeShown")
@system unittest
{
    import core.time : msecs;

    // A loop the window system does not pace (X11) waits, before its next
    // frame, until its last present is shown; what completed is stamped then.
    FrameVk vk;
    vk.presentWait = true;
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk, pool);
    waitAnswer = VkResult.VK_SUCCESS;
    shownUpTo = lastBlockingTimeout = 0;
    PresentWait none;
    assert(!none.waitForNewest(vk, 20.msecs), "nothing outstanding: no wait");
    assert(lastBlockingTimeout == 0);

    const sc = cast(VkSwapchainKHR) cast(void*) 0x40;
    p.presentWait.submitted(sc, 1);
    p.presentWait.submitted(sc, 2);
    assert(!p.presentWait.waitForNewest(vk, 20.msecs), "not shown in time");
    assert(lastBlockingTimeout == 20_000_000 && p.presentWait.outstanding == 2);

    shownUpTo = 2;
    ulong[2] seen;
    size_t count;
    void sink(ulong id, MonoTime) { seen[count++] = id; }
    assert(p.presentWait.waitForNewest(vk, 20.msecs, &sink));
    assert(count == 2 && seen == [1, 2] && p.presentWait.completed == 2);

    p.presentWait.submitted(sc, 3);
    waitAnswer = VkResult.VK_ERROR_SURFACE_LOST_KHR;
    assert(!p.presentWait.waitForNewest(vk, 20.msecs) && p.presentWait.outstanding == 0);
    waitAnswer = VkResult.VK_SUCCESS;
    lastBlockingTimeout = 0;
}

@("vulkan_wsi.presenter.aPresentId2SwapchainIsPolledThroughPresentWait2")
@system unittest
{
    import core.time : msecs;

    // `OPL20`, `OPL21`: the ids of a swapchain created for present ids and
    // waits 2 are polled with `vkWaitForPresent2KHR`, with a zero timeout,
    // never with the first extension's wait.
    FrameVk vk;
    PresentWait wait;
    const sc = cast(VkSwapchainKHR) cast(void*) 0x50;
    shownUpTo = presentWaits = presentWaits2 = lastBlockingTimeout = 0;
    waitAnswer = VkResult.VK_SUCCESS;
    wait.submitted(sc, 1, true);
    wait.submitted(sc, 2, true);
    assert(wait.pollCompleted(vk) == 0 && presentWaits2 == 1 && presentWaits == 0);
    shownUpTo = 2;
    assert(wait.pollCompleted(vk) == 2 && wait.completed == 2);
    assert(presentWaits == 0 && lastBlockingTimeout == 0, "polled, never waited");

    // The X11 pacing wait goes through it too, with its timeout.
    wait.submitted(sc, 3, true);
    shownUpTo = 3;
    assert(wait.waitForNewest(vk, 20.msecs) && lastBlockingTimeout == 20_000_000);
    assert(presentWaits == 0);
    lastBlockingTimeout = 0;
}

@("vulkan_wsi.presenter.asksForTheBorrowItsWindowSystemNeeds")
@system unittest
{
    // A surface on a window system that lends its connection, and the
    // values no backend makes: nothing may be called without the borrow.
    static struct LentVk
    {
        FrameVk base;
        alias base this;
        BackendKind backend;
    }
    LentVk vk;
    vk.backend = BackendKind.wayland;
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk.base, pool);
    size_t recorded;
    auto record(uint) { ++recorded; return presentationOk(); }
    fenceAnswer = acquireAnswer = presentAnswer = VkResult.VK_SUCCESS;
    acquires = resets = submits = 0;

    assert(p.presentFrame!record(vk, pool).hasError);
    vk.backend = BackendKind.appkit;
    assert(p.presentFrame!record(vk, pool).hasError);
    assert(acquires == 0 && resets == 0 && submits == 0 && recorded == 0);

    // Where nothing is lent, nothing is asked for.
    vk.backend = BackendKind.x11;
    auto shown = p.presentFrame!record(vk, pool);
    assert(!shown.hasError && shown.value.presented && recorded == 1);

    // No commands behind this one: the refusal comes before any is called.
    import sparkles.vulkan_wsi.context : VulkanContext;
    import sparkles.wsi.types : PhysicalSize;

    VulkanContext context;
    context.backend = BackendKind.wayland;
    Presenter unbuilt;
    assert(unbuilt.rebuild(context, PhysicalSize(64, 64), true).hasError);
    assert(unbuilt.stats == PresentStats.init);
}

version (unittest) version (linux)
{
    // Fences that behave: a reset takes the signal away, a submit gives it
    // back at once, and a wait without a limit for one that nobody will signal
    // is reported instead of made. Submits and presents are counted.
    private bool[void*] unsignalled;
    private bool waitsForEver;
    private uint drawnSubmits, emptySubmits, presents;

    private extern (C) nothrow
    {
        VkResult honestWait(VkDevice, uint count, const(VkFence)* fences, VkBool32, ulong timeout)
        {
            foreach (fence; fences[0 .. count])
                if (cast(void*) fence in unsignalled)
                {
                    waitsForEver |= timeout == ulong.max;
                    return VkResult.VK_TIMEOUT;
                }
            return VkResult.VK_SUCCESS;
        }

        VkResult honestReset(VkDevice, uint count, const(VkFence)* fences)
        {
            foreach (fence; fences[0 .. count])
                unsignalled[cast(void*) fence] = true;
            return VkResult.VK_SUCCESS;
        }

        VkResult honestSubmit(VkQueue, uint, const(VkSubmitInfo)* info, VkFence fence)
        {
            assert(info.waitSemaphoreCount == 1, "the acquire's semaphore is waited for");
            ++(info.commandBufferCount ? drawnSubmits : emptySubmits);
            assert(info.signalSemaphoreCount == info.commandBufferCount,
                "nobody would wait for the semaphore of an empty submit");
            unsignalled.remove(cast(void*) fence);
            return VkResult.VK_SUCCESS;
        }

        VkResult countedPresent(VkQueue, const(VkPresentInfoKHR)*)
        {
            ++presents;
            return VkResult.VK_SUCCESS;
        }
    }

    // A context that says whose borrow its surface needs, as
    // `VulkanContext` does, with the fences above.
    private struct SurfaceVk
    {
        FrameVk base;
        alias base this;
        BackendKind backend;
        ConnectionId connection;

        this(NativeConnection of)
        {
            backend = of.id.backend;
            connection = of.id;
            base.device.waitForFences = &honestWait;
            base.device.resetFences = &honestReset;
            base.device.queueSubmit = &honestSubmit;
            base.device.queuePresentKHR = &countedPresent;
            fenceAnswer = acquireAnswer = presentAnswer = waitAnswer = VkResult.VK_SUCCESS;
            unsignalled = null;
            waitsForEver = false;
            drawnSubmits = emptySubmits = presents = 0;
        }
    }

    // A Wayland backend of the program's, on a socket pair whose other end
    // never answers: a real connection to borrow, and no display server.
    // `WAYLAND_SOCKET` is process-wide, so its tests are `@serial`.
    private struct Lending
    {
        import sparkles.event_horizon.loop : DefaultLoop;
        import sparkles.wsi.platform.wayland : WaylandWsi;

        DefaultLoop loop;
        WaylandWsi wsi; // closes before the loop does
        int peer = -1;

        @disable this(this);

        // Null without an event loop on this host.
        static Lending* open() @system
        {
            import core.stdc.stdio : snprintf;
            import core.sys.posix.stdlib : setenv, unsetenv;
            import core.sys.posix.sys.socket : AF_UNIX, SOCK_STREAM, socketpair;
            import sparkles.event_horizon.loop : LoopConfig;

            auto made = new Lending;
            if (DefaultLoop.create(made.loop, LoopConfig()).hasError)
                return null;
            int[2] ends;
            assert(socketpair(AF_UNIX, SOCK_STREAM, 0, ends) == 0);
            made.peer = ends[1];
            char[12] number = 0;
            snprintf(number.ptr, number.length, "%d", ends[0]);
            setenv("WAYLAND_SOCKET", number.ptr, 1); // the client takes the descriptor
            auto opened = WaylandWsi.open(made.wsi, made.loop);
            unsetenv("WAYLAND_SOCKET");
            assert(!opened.hasError);
            return made;
        }

        void close() @system
        {
            import core.sys.posix.unistd : posixClose = close;

            cast(void) wsi.close();
            if (peer >= 0)
                posixClose(peer);
            peer = -1;
        }
    }
}

version (linux)
@("vulkan_wsi.presenter.takesOnlyTheBorrowOfItsOwnConnection")
@serial @system unittest
{
    import sparkles.test_runner.skip : skipTest;

    auto own = Lending.open(), other = Lending.open();
    if (own is null || other is null)
        skipTest("no event loop on this host");
    scope (exit)
    {
        own.close();
        other.close();
    }
    auto borrow = own.wsi.beginNativeIo().value;
    auto foreign = other.wsi.beginNativeIo().value;
    assert(borrow.ready && foreign.ready);

    auto vk = SurfaceVk(borrow);
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk.base, pool);
    auto record(uint) => presentationOk();
    acquires = 0;
    assert(p.presentFrame!record(vk, pool, borrow: foreign).error.fault
        == PresentationFault.notLent);
    assert(acquires == 0 && drawnSubmits == 0);
    assert(p.presentFrame!record(vk, pool, borrow: borrow).value.presented);

    // A surface that names no connection is nobody's, so no borrow is its.
    vk.connection = ConnectionId.init;
    assert(p.presentFrame!record(vk, pool, borrow: borrow).error.fault
        == PresentationFault.notLent);

    // A window system that lends nothing asks for nothing, but a token that is
    // passed has to be the connection's.
    vk.backend = BackendKind.x11;
    vk.connection = borrow.id;
    assert(p.presentFrame!record(vk, pool).value.presented);
    assert(p.presentFrame!record(vk, pool, borrow: borrow).value.presented);
    assert(p.presentFrame!record(vk, pool, borrow: foreign).error.fault
        == PresentationFault.notLent);
}

version (linux)
@("vulkan_wsi.presenter.aFrameThatEndsInRecordLeavesThePresenterUsable")
@serial @system unittest
{
    import sparkles.base.expected : err;
    import sparkles.test_runner.skip : skipTest;

    auto own = Lending.open();
    if (own is null)
        skipTest("no event loop on this host");
    scope (exit) own.close();
    auto borrow = own.wsi.beginNativeIo().value;
    auto vk = SurfaceVk(borrow);
    Presenter p;
    CommandPool pool;
    readyPresenter(p, vk.base, pool);

    // The slots in turn, twice each: whatever a frame left behind would be
    // waited for when its slot comes round.
    void nextFramesAreShown()
    {
        auto record(uint) => presentationOk();
        const before = presents;
        foreach (_; 0 .. 4)
            assert(p.presentFrame!record(vk, pool, borrow: borrow).value.presented);
        assert(!waitsForEver && presents == before + 4);
    }

    // `record` ends the borrow: its work goes in, and only the present is left
    // out.
    auto ends(uint)
    {
        assert(!own.wsi.endNativeIo(borrow).hasError);
        return presentationOk();
    }

    auto ended = p.presentFrame!ends(vk, pool, borrow: borrow);
    assert(ended.error.fault == PresentationFault.notLent);
    assert(drawnSubmits == 1 && emptySubmits == 0 && presents == 0);
    borrow = own.wsi.beginNativeIo().value;
    nextFramesAreShown();

    // `record` fails: its commands are not submitted, and nothing is owed.
    drawnSubmits = presents = 0;
    auto fails(uint) => err!void("no glyphs");
    auto failed = p.presentFrame!fails(vk, pool, borrow: borrow);
    assert(failed.error.fault == PresentationFault.recording);
    assert(drawnSubmits == 0 && emptySubmits == 1 && presents == 0);
    nextFramesAreShown();
}

version (linux)
@("vulkan_wsi.presenter.aRecordThatClosesTheWindowSystemIsTheLastCall")
@serial @system unittest
{
    import sparkles.base.expected : err, ok;
    import sparkles.test_runner.skip : skipTest;

    auto own = Lending.open();
    if (own is null)
        skipTest("no event loop on this host");
    scope (exit) own.close();
    auto borrow = own.wsi.beginNativeIo().value;
    auto vk = SurfaceVk(borrow);
    Presenter p;
    CommandPool pool;
    bool complain;
    auto closes(uint)
    {
        // The order a program closes in: what presents, then the window system.
        p.sync.destroy(vk);
        p.sync = FrameSync.init;
        p.swapchain = Swapchain.init;
        cast(void) own.wsi.close();
        return complain ? err!void("the window was closed") : ok!string();
    }

    // On a window system that lends its connection and on one that does not,
    // whether or not `record` calls it a failure.
    foreach (backend; [BackendKind.wayland, BackendKind.x11])
        foreach (says; [false, true])
        {
            readyPresenter(p, vk.base, pool);
            if (!borrow.ready)
            {
                own.close();
                own = Lending.open();
                borrow = own.wsi.beginNativeIo().value;
            }
            vk = SurfaceVk(borrow);
            vk.backend = backend;
            complain = says;
            auto last = p.presentFrame!closes(vk, pool,
                borrow: backend == BackendKind.x11 ? NativeConnection.init : borrow);
            assert(last.error.fault == PresentationFault.recording);
            assert((last.error.message == "the window was closed") == says);
            assert(drawnSubmits == 0 && emptySubmits == 0 && presents == 0 && !p.ready);
        }
}
