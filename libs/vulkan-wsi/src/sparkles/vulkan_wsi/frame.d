/**
Frame synchronisation: the semaphores, fences and the rules for reusing them.

Presenting a frame is four Vulkan calls — acquire, wait, submit, present — and
almost none of the difficulty is in the calls. It is in what may be reused
when, and the failures are not compile errors or even runtime errors: they are
a validation message, a hang, or a frame that renders into an image the display
is still scanning out. This module owns those rules so a caller writes the four
calls and gets them right.

$(B Three objects, three different lifetimes.) It is tempting to size all of
them by frames-in-flight and be done. Two of them are:

$(UL
$(LI $(B `imageAvailable`), signalled by `vkAcquireNextImageKHR` and waited on
    by the submit — per $(I frame in flight), because only one acquire is
    outstanding per frame slot.)
$(LI $(B `inFlight`), the fence the submit signals, which is what lets the CPU
    know the slot's command buffer is free again — per $(I frame in flight),
    for the same reason.)
$(LI $(B `renderFinished`), signalled by the submit and waited on by the
    present — per $(I swapchain image), $(B not) per frame. This is the one
    that is routinely got wrong, and $(LREF FrameSync) exists mostly to get it
    right; see $(LREF FrameSync.renderFinished).))

$(B And a fourth thing that is not an object.) A frame slot coming round again
says nothing about the $(I image) the presentation engine handed back — with
mailbox, or with more images than frame slots, the same image can return while
an earlier frame is still drawing into it. $(LREF FrameSync.waitForImage)
tracks which fence guards each image so that case waits instead of racing.

Skia's Graphite backend does its own recording, but it does not own the
swapchain and does not present, so this is the layer that stays underneath it
unchanged.
*/
module sparkles.vulkan_wsi.frame;

import sparkles.base.expected : err, ok;

import sparkles.vulkan;
import sparkles.vulkan_wsi.error;

version (unittest)
    import sparkles.vulkan_wsi.context : VulkanContext;

/**
What a `vkAcquireNextImageKHR` result means for the frame in progress.

The interesting case is `VK_SUBOPTIMAL_KHR`, because the obvious reading of it
is wrong. "Suboptimal" sounds like "throw this frame away and rebuild", but the
acquire $(I succeeded): it returned an image index and it $(B signalled the
semaphore). Abandoning the frame there leaves a signalled semaphore with
nothing waiting on it, and the next acquire on that same semaphore is a
validation error — in practice a hang, since the loop then waits on a
semaphore whose signal was already consumed by nothing.

So a suboptimal frame is drawn and presented like any other, and the swapchain
is rebuilt $(I after) it. `VK_ERROR_OUT_OF_DATE_KHR` is the opposite: no index,
no signal, nothing to unwind, rebuild now.
*/
struct AcquireDecision
{
    /// Record, submit and present this frame.
    bool proceed;

    /// Rebuild the swapchain — before the next frame if $(D proceed), now if not.
    bool recreate;

    /// A genuine failure, as opposed to a resize or an empty tick.
    bool failed;

    /// Neither a frame nor a rebuild: a finite-timeout acquire that came up empty.
    bool idle() const @safe pure nothrow @nogc
        => !proceed && !recreate && !failed;
}

/// ditto
AcquireDecision decideAcquire(VkResult r) @safe pure nothrow @nogc
{
    with (VkResult) switch (r)
    {
        case VK_SUCCESS:
            return AcquireDecision(proceed: true);

        // Signalled the semaphore and gave us an index: finish the frame, then
        // rebuild. See the note above — this is the case worth reading twice.
        case VK_SUBOPTIMAL_KHR:
            return AcquireDecision(proceed: true, recreate: true);

        // Signalled nothing. Rebuild before trying again.
        case VK_ERROR_OUT_OF_DATE_KHR:
        case VK_ERROR_SURFACE_LOST_KHR:
            return AcquireDecision(recreate: true);

        // Only reachable with a finite timeout: no image yet, and nothing is
        // wrong. The caller ticks again.
        case VK_TIMEOUT:
        case VK_NOT_READY:
            return AcquireDecision.init;

        default:
            return AcquireDecision(failed: true);
    }
}

/**
The per-frame and per-image synchronisation objects for one swapchain.

Sized from the swapchain's image count. A resize keeps the per-frame
slots (`imageAvailable`, `inFlight`) and replaces only `renderFinished`
— a present may still be waiting on the old set. The intended order of
a frame, which is the order the members are written to enforce:

---
sync.waitForFrame(vk);                       // slot's previous submit is done
const got = sync.acquire(vk, swapchain);     // → AcquireDecision + image index
if (!got.decision.proceed) { ...rebuild or tick... }
sync.waitForImage(vk, got.index);            // an earlier frame may still hold it
sync.beginFrame(vk, got.index);              // reset the fence, claim the image
// ... record into a command buffer ...
sync.submit(vk, cmd, got.index);
swapchain.present(vk, got.index, sync.renderFinished(got.index));
sync.advance();
---

$(B The fence is reset in `beginFrame`, not in `waitForFrame`.) Resetting it up
front reads more naturally and deadlocks: an acquire that bails between the two
leaves an unsignalled fence that no submit will ever signal, and the next
`waitForFrame` on that slot waits forever. Reset only once the frame is
certain to be submitted.
*/
struct FrameSync
{
    /// Frames the CPU may run ahead of the presentation engine.
    enum uint defaultFramesInFlight = 2;

    /// Per frame in flight.
    private VkSemaphore[] _imageAvailable;
    private VkFence[] _inFlight;

    /// Per swapchain image.
    private VkSemaphore[] _renderFinished;

    /**
    `renderFinished` retired by a resize, and the `epoch` each was retired
    at. A present may still be waiting on them, so they cannot be destroyed
    (or reused) until the queue is done with them.
    */
    private VkSemaphore[] _retired;
    private ulong[] _retiredAt; // ditto

    /// The owner's presentation-attempt count, which retired semaphores are
    /// stamped with. Increment before every present, including rejected ones:
    /// an out-of-date present still queues semaphore waits.
    ulong epoch;

    /**
    Which frame's fence, if any, is still guarding each image.

    Borrowed from `_inFlight` — never created or destroyed here. `null` means
    no frame has drawn into that image yet.
    */
    private VkFence[] _imageGuard;
    private bool[] _imagePresented;
    private ulong[] _acquireProofEpoch;
    private bool[] _acquireProofPending;
    private bool _presentationCompletionKnown;
    private ulong _completedPresentEpoch;

    /// Per frame slot: its submit failed, so its fence is unsignalled and its
    /// acquire's semaphore is not waited for, until $(LREF settle) submits.
    private bool[] _unsettled;

    private uint _frame;

    @disable this(this);

    /**
    Create the objects for a swapchain of `imageCount` images.

    `framesInFlight` is a latency/throughput dial, not a correctness one: 1
    means the CPU waits for each frame to finish before starting the next, 2 is
    the usual balance, and more mostly adds input lag.
    */
    static PresentationResult!void create(Context)(out FrameSync sync,
        ref Context vk,
        uint imageCount, uint framesInFlight = defaultFramesInFlight) @system nothrow
    in (imageCount > 0, "a swapchain always has at least one image")
    in (framesInFlight > 0, "at least one frame must be in flight")
    {
        sync._imageAvailable = new VkSemaphore[framesInFlight];
        sync._inFlight = new VkFence[framesInFlight];
        sync._renderFinished = new VkSemaphore[imageCount];
        sync._imageGuard = new VkFence[imageCount];
        sync._imagePresented = new bool[imageCount];
        sync._acquireProofEpoch = new ulong[framesInFlight];
        sync._acquireProofPending = new bool[framesInFlight];
        sync._unsettled = new bool[framesInFlight];

        auto semInfo = vkInfo(VkSemaphoreCreateInfo());

        // Created signalled: the first `waitForFrame` on each slot has no
        // submit to wait for, and an unsignalled fence would hang it.
        auto fenceInfo = vkInfo(VkFenceCreateInfo(
            flags: VkFenceCreateFlagBits.VK_FENCE_CREATE_SIGNALED_BIT,
        ));

        foreach (i; 0 .. framesInFlight)
        {
            auto s = vk.device.createSemaphore(
                vk.device.device, &semInfo, null, &sync._imageAvailable[i]).check;
            if (s.hasError)
            {
                sync.destroy(vk);
                return err!void("vkCreateSemaphore: " ~ describeResult(s.error));
            }

            auto f = vk.device.createFence(
                vk.device.device, &fenceInfo, null, &sync._inFlight[i]).check;
            if (f.hasError)
            {
                sync.destroy(vk);
                return err!void("vkCreateFence: " ~ describeResult(f.error));
            }
        }

        foreach (i; 0 .. imageCount)
        {
            auto s = vk.device.createSemaphore(
                vk.device.device, &semInfo, null, &sync._renderFinished[i]).check;
            if (s.hasError)
            {
                sync.destroy(vk);
                return err!void("vkCreateSemaphore: " ~ describeResult(s.error));
            }
        }

        return ok!string();
    }

    /// The frame slot the next frame will use.
    uint frame() const @safe pure nothrow @nogc => _frame;

    /// How many frames may be in flight at once.
    uint framesInFlight() const @safe pure nothrow @nogc
        => cast(uint) _inFlight.length;

    /// How many swapchain images this was sized for.
    uint imageCount() const @safe pure nothrow @nogc
        => cast(uint) _renderFinished.length;

    /// A completed submit waited on an acquisition of a previously presented
    /// image. Its prior present completed; older swapchains may be retired.
    bool presentationCompletionKnown() const @safe pure nothrow @nogc
        => _presentationCompletionKnown;

    /// Retirement epochs at or before this one have a presentation proof.
    ulong completedPresentEpoch() const @safe pure nothrow @nogc
        => _completedPresentEpoch;

    /// Notes a successful (including suboptimal) presentation of this image.
    void notePresent(uint imageIndex) @safe pure nothrow @nogc
    {
        if (imageIndex < _imagePresented.length) _imagePresented[imageIndex] = true;
    }

    private void noteSubmit(uint imageIndex) @safe pure nothrow @nogc
    {
        if (_frame >= _acquireProofPending.length) return;
        _acquireProofPending[_frame] = imageIndex < _imagePresented.length && _imagePresented[imageIndex];
        _acquireProofEpoch[_frame] = epoch;
    }

    // Also used by the presenter's nonblocking fence wait. A plain rendering
    // fence is insufficient: only a submit that waited for a returned image
    // proves the preceding present of that image has completed.
    package void frameCompleted(uint slot) @safe pure nothrow @nogc
    {
        if (slot >= _acquireProofPending.length || !_acquireProofPending[slot]) return;
        const proof = _acquireProofEpoch[slot];
        if (!_presentationCompletionKnown || proof > _completedPresentEpoch)
            _completedPresentEpoch = proof;
        _presentationCompletionKnown = true;
        _acquireProofPending[slot] = false;
    }

    /**
    The semaphore `vkAcquireNextImageKHR` signals for the current frame.

    Not `const`, here and below: handing back a handle hands back mutable
    access to the object it names, and `const` would only propagate onto the
    pointer — where it means nothing to Vulkan and everything to the type
    system, which then refuses to pass it to a command that takes a handle.
    */
    VkSemaphore imageAvailable() @safe pure nothrow @nogc
        => _imageAvailable[_frame];

    /// The fence the current frame's submit signals.
    VkFence inFlight() @safe pure nothrow @nogc => _inFlight[_frame];

    /**
    The semaphore the submit signals and the present waits on, $(B per image).

    Keying this by frame slot instead is the mistake worth naming, because it
    passes every test that does not involve a driver. Presentation order is not
    frame order: `vkQueuePresentKHR` waits on this semaphore and the
    presentation engine consumes it whenever it gets to that image, so a frame
    slot coming round again says nothing about whether the present that used
    its semaphore has been serviced. Reusing it then signals a semaphore with a
    pending wait already on it, which is
    `VUID-vkQueueSubmit-pSignalSemaphores-00067`.

    Keyed by image, the semaphore cannot be signalled again until that image is
    reacquired, and an image is only reacquired once its present completed.
    */
    VkSemaphore renderFinished(uint imageIndex) @safe pure nothrow @nogc
    in (imageIndex < _renderFinished.length, "image index is out of range")
        => _renderFinished[imageIndex];

    /**
    Submits what a failed submit left owing: no commands, only the wait for the
    slot's acquire and the signal of its fence. Without it nothing would ever
    signal that fence.

    The waits below begin with this, so a failed submit makes none of them wait
    for ever: they work again, or return the error of this submit at once. Call
    it first to tell that error from the wait's own.
    */
    VkExpected!void settle(Context)(ref Context vk) @system nothrow
    {
        foreach (slot, unsettled; _unsettled)
            if (unsettled)
            {
                // A submit that failed for want of memory left the semaphore
                // and the fence as they were, so this is the same one again.
                auto again = submitSlot(vk, cast(uint) slot, null, null);
                if (again.hasError)
                    return again;
            }
        return check(VkResult.VK_SUCCESS);
    }

    /**
    Wait for the current slot's previous submit to finish.

    Does $(B not) reset the fence — see the note on $(LREF FrameSync).
    */
    VkExpected!void waitForFrame(Context)(ref Context vk,
        ulong timeout = ulong.max)
        @system nothrow
    {
        auto settled = settle(vk);
        if (settled.hasError)
            return settled;
        auto fence = _inFlight[_frame];
        const result = vk.device.waitForFences(vk.device.device, 1, &fence, VK_TRUE, timeout);
        if (result == VkResult.VK_SUCCESS) frameCompleted(_frame);
        return check(result);
    }

    /**
    Wait for whichever earlier frame is still drawing into `imageIndex`.

    Usually a no-op: the frame that last used the image is normally the one
    `waitForFrame` just waited for. It is not a no-op when there are more
    images than frame slots, or under `MAILBOX`, where the presentation engine
    can hand back an image out of order.
    */
    VkExpected!void waitForImage(Context)(ref Context vk, uint imageIndex,
        ulong timeout = ulong.max) @system nothrow
    in (imageIndex < _imageGuard.length, "image index is out of range")
    {
        auto guard = _imageGuard[imageIndex];
        if (guard is null || guard is _inFlight[_frame])
            return check(VkResult.VK_SUCCESS);

        auto settled = settle(vk);
        if (settled.hasError)
            return settled;
        const result = vk.device.waitForFences(vk.device.device, 1, &guard, VK_TRUE, timeout);
        if (result == VkResult.VK_SUCCESS)
            foreach (slot, fence; _inFlight) if (guard is fence) frameCompleted(cast(uint)slot);
        return check(result);
    }

    /**
    Commit to submitting this frame: reset the slot's fence and claim the image.

    Call once the acquire has succeeded and $(LREF waitForImage) has returned —
    past this point the fence is unsignalled, so the frame $(I must) reach a
    submit or the slot deadlocks: $(LREF submitNothing) for one given up on.
    One that fails counts: $(LREF settle).
    */
    VkExpected!void beginFrame(Context)(ref Context vk, uint imageIndex)
        @system nothrow
    in (imageIndex < _imageGuard.length, "image index is out of range")
    {
        auto fence = _inFlight[_frame];
        auto reset = check(vk.device.resetFences(vk.device.device, 1, &fence));
        if (reset.hasError)
            return reset;

        _imageGuard[imageIndex] = fence;
        if (_frame < _acquireProofPending.length) _acquireProofPending[_frame] = false;
        return check(VkResult.VK_SUCCESS);
    }

    /**
    Submit `cmd` for `imageIndex`, wired to this frame's synchronisation.

    The wait stage is `COLOR_ATTACHMENT_OUTPUT` rather than `TOP_OF_PIPE`: the
    acquire only has to have completed by the time anything is written to the
    colour attachment, so vertex work overlaps with the wait instead of the
    whole pipeline stalling on it.
    */
    VkExpected!void submit(Context)(ref Context vk, VkCommandBuffer cmd,
        uint imageIndex)
        @system nothrow
    in (imageIndex < _renderFinished.length, "image index is out of range")
    {
        auto signal = _renderFinished[imageIndex];
        auto buffer = cmd;
        auto submitted = submitSlot(vk, _frame, (&buffer)[0 .. 1], (&signal)[0 .. 1]);
        if (!submitted.hasError) noteSubmit(imageIndex);
        return submitted;
    }

    /**
    Submits the frame that $(LREF beginFrame) began without drawing it, for a
    frame given up on: no commands run, and nothing is left to present. The
    slot's wait for its acquire ends and its fence signals, as after
    $(LREF submit), so the slot can go round again. The image stays acquired:
    only a new swapchain brings it back.
    */
    VkExpected!void submitNothing(Context)(ref Context vk, uint imageIndex)
        @system nothrow
    in (imageIndex < _renderFinished.length, "image index is out of range")
    {
        auto submitted = submitSlot(vk, _frame, null, null);
        if (!submitted.hasError) noteSubmit(imageIndex);
        return submitted;
    }

    // Waits for the acquire of `slot` and signals its fence, `buffers` between.
    private VkExpected!void submitSlot(Context)(ref Context vk, uint slot,
        scope VkCommandBuffer[] buffers, scope VkSemaphore[] signals) @system nothrow
    {
        auto wait = _imageAvailable[slot];
        VkPipelineStageFlags waitStage =
            VkPipelineStageFlagBits.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;

        auto info = vkInfo(VkSubmitInfo(
            waitSemaphoreCount: 1,
            pWaitSemaphores: &wait,
            pWaitDstStageMask: &waitStage,
            commandBufferCount: cast(uint) buffers.length,
            pCommandBuffers: buffers.ptr,
            signalSemaphoreCount: cast(uint) signals.length,
            pSignalSemaphores: signals.ptr,
        ));

        auto submitted = check(vk.device.queueSubmit(vk.queue, 1, &info, _inFlight[slot]));
        _unsettled[slot] = submitted.hasError;
        return submitted;
    }

    /// Move to the next frame slot, wrapping.
    void advance() @safe pure nothrow @nogc
    {
        _frame = cast(uint)((_frame + 1) % _inFlight.length);
    }

    /**
    Wait for every in-flight submit to finish.

    This is the wait a resize needs — not `vkDeviceWaitIdle`. Idle waits for
    the presentation engine as well, which on FIFO is a vsync, and a drag
    that rebuilds every size would then crawl. The fences only wait for the
    GPU work we submitted; `oldSwapchain` keeps the old images alive until
    the display has finished with them.

    A no-op when nothing has been created yet, so the first `rebuild` can
    call it unconditionally.
    */
    VkExpected!void waitAll(Context)(ref Context vk,
        ulong timeout = ulong.max)
        @system nothrow
    {
        if (_inFlight.length == 0)
            return check(VkResult.VK_SUCCESS);

        auto settled = settle(vk);
        if (settled.hasError)
            return settled;
        const result = vk.device.waitForFences(vk.device.device, cast(uint) _inFlight.length,
            _inFlight.ptr, VK_TRUE, timeout);
        if (result == VkResult.VK_SUCCESS)
            foreach (slot; 0 .. _inFlight.length) frameCompleted(cast(uint)slot);
        return check(result);
    }

    /**
    Wait at most `timeoutNs` for every in-flight submit to finish: `true`
    when they have, `false` when the time ran out first.

    $(LREF waitAll) with a finite timeout cannot say which — `VK_TIMEOUT`
    is a non-negative code, so it succeeds. A caller with a deadline of
    its own (a surface the platform takes back) needs the difference.
    */
    VkExpected!bool finishedWithin(Context)(ref Context vk, ulong timeoutNs)
        @system nothrow
    {
        if (_inFlight.length == 0)
            return ok!VkResult(true);
        auto settled = settle(vk);
        if (settled.hasError)
            return err!bool(settled.error);
        const r = vk.device.waitForFences(vk.device.device, cast(uint) _inFlight.length,
            _inFlight.ptr, VK_TRUE, timeoutNs);
        return r == VkResult.VK_TIMEOUT ? ok!VkResult(false) : check(r, true);
    }

    /**
    Drop the association between images and fences.

    The images belong to a swapchain that is about to be retired. The fences
    themselves stay — they are per frame slot, not per image — but they no
    longer guard anything a subsequent `waitForImage` should wait on.
    */
    void forgetImages() @safe pure nothrow @nogc
    {
        foreach (ref guard; _imageGuard)
            guard = null;
        _imagePresented[] = false;
    }

    /**
    Replace the per-image semaphores for a new swapchain.

    The old `renderFinished` set is not destroyed here. `vkQueuePresentKHR`
    may still be waiting on it — $(LREF waitAll) only waits for the submit
    that *signalled* those semaphores, not for the present that waits on
    them — and signalling one again is
    `VUID-vkQueueSubmit-pSignalSemaphores-00067`. The old set is retired
    and $(LREF reap) destroys it once the queue is idle.

    Frame slots (`imageAvailable`, `inFlight`) are reused: `waitAll` has
    already waited the submits those belong to.
    */
    PresentationResult!void replaceImages(Context)(ref Context vk,
        uint imageCount)
        @system nothrow
    in (imageCount > 0, "a swapchain always has at least one image")
    {
        _retired ~= _renderFinished;
        foreach (_; _renderFinished)
            _retiredAt ~= epoch;
        _renderFinished = new VkSemaphore[imageCount];
        _imageGuard = new VkFence[imageCount];
        _imagePresented = new bool[imageCount];

        auto semInfo = vkInfo(VkSemaphoreCreateInfo());
        foreach (i; 0 .. imageCount)
        {
            auto s = vk.device.createSemaphore(
                vk.device.device, &semInfo, null, &_renderFinished[i]).check;
            if (s.hasError)
            {
                foreach (created; _renderFinished[0 .. i])
                    if (created !is null)
                        vk.device.destroySemaphore(vk.device.device, created, null);
                _renderFinished = null;
                return err!void("vkCreateSemaphore: " ~ describeResult(s.error));
            }
        }

        return ok!string();
    }

    /**
    Makes this fit a swapchain of `imageCount` images: $(LREF create) the
    first time, $(LREF replaceImages) from then on.

    Ask this, not whether `imageCount` is 0, which is the better question only
    until a `replaceImages` fails. It leaves no per-image semaphore, but the
    frame slots and what is retired are still owned, and a second `create`
    would drop them.
    */
    PresentationResult!void setImages(Context)(ref Context vk, uint imageCount)
        @system nothrow
        => framesInFlight == 0 ? create(this, vk, imageCount) : replaceImages(vk, imageCount);

    /// `true` when $(LREF reap) has retired semaphores to destroy.
    bool hasRetired() const @safe pure nothrow @nogc => _retired.length > 0;

    /**
    Destroy semaphores retired by $(LREF replaceImages).

    Presentation completion must already be established, for example by
    waiting for reacquisition of an image presented by a newer swapchain.
    Rendering-frame counts alone do not establish this. `limit` caps how
    many this call destroys. $(LREF Swapchain.reap) has the same contract.
    */
    void reap(Context)(ref Context vk, uint limit = uint.max) @system nothrow
    {
        if (_retired.length == 0 || vk.device.device is null)
            return;

        uint n;
        if (vk.device.destroySemaphore !is null)
            foreach (s; _retired)
            {
                if (n >= limit)
                    break;
                if (s !is null)
                    vk.device.destroySemaphore(vk.device.device, s, null);
                n++;
            }
        else
            n = limit < _retired.length ? limit : cast(uint) _retired.length;

        _retired = n >= _retired.length ? null : _retired[n .. $];
        _retiredAt = n >= _retiredAt.length ? null : _retiredAt[n .. $];
    }

    /**
    Destroy the semaphores retired at `epoch` or before, the oldest first,
    and keep the rest; the contract is $(LREF reap)'s.
    */
    void reapThrough(Context)(ref Context vk, ulong epoch) @system nothrow
    {
        uint n;
        while (n < _retiredAt.length && _retiredAt[n] <= epoch)
            n++;
        if (n)
            reap(vk, n);
    }

    /**
    Destroy every object created here.

    Waits for the queue first: `renderFinished` may still be the wait of an
    in-flight present, and destroying it before that present completes is
    `VUID-vkDestroySemaphore-semaphore-01137`. A resize uses $(LREF reap)
    after the same wait rather than destroying the whole object; teardown
    still comes through here.
    */
    void destroy(Context)(ref Context vk) @system nothrow
    {
        if (vk.device.device is null)
            return;

        if (vk.device.queueWaitIdle !is null && vk.queue !is null)
            vk.device.queueWaitIdle(vk.queue);

        if (vk.device.destroySemaphore !is null)
        {
            foreach (s; _imageAvailable)
                if (s !is null)
                    vk.device.destroySemaphore(vk.device.device, s, null);
            foreach (s; _renderFinished)
                if (s !is null)
                    vk.device.destroySemaphore(vk.device.device, s, null);
            foreach (s; _retired)
                if (s !is null)
                    vk.device.destroySemaphore(vk.device.device, s, null);
        }

        if (vk.device.destroyFence !is null)
            foreach (f; _inFlight)
                if (f !is null)
                    vk.device.destroyFence(vk.device.device, f, null);

        _imageAvailable = null;
        _renderFinished = null;
        _retired = null;
        _retiredAt = null;
        _inFlight = null;
        _imageGuard = null;
        _imagePresented = null;
        _acquireProofEpoch = null;
        _acquireProofPending = null;
        _unsettled = null;
        _presentationCompletionKnown = false;
        _completedPresentEpoch = 0;
        _frame = 0;
    }
}

/// Rendering age and an initial acquisition prove nothing about presentation.
/// Only a completed submit waiting on a returned image advances retirement.
@("vulkan_wsi.frame.retirementRequiresReacquisitionCompletion")
@system nothrow unittest
{
    FrameSync sync;
    sync._imagePresented = new bool[3];
    sync._acquireProofEpoch = new ulong[2];
    sync._acquireProofPending = new bool[2];
    sync._inFlight = new VkFence[2];
    sync.epoch = 100;
    sync.noteSubmit(0);
    sync.frameCompleted(0);
    assert(!sync.presentationCompletionKnown, "a new image has no prior present to complete");
    sync.notePresent(0);
    sync.noteSubmit(1);
    sync.frameCompleted(0);
    assert(!sync.presentationCompletionKnown, "a different image is not a reacquisition");
    sync.noteSubmit(0);
    assert(!sync.presentationCompletionKnown, "acquisition must also finish on the GPU");
    ++sync.epoch; // a subsequent present can be rejected, but still queues waits
    static struct TimeoutDevice
    {
        VkDevice device;
        VkResult waitForFences(VkDevice, uint, const(VkFence)*, VkBool32, ulong)
            @safe pure nothrow @nogc => VkResult.VK_TIMEOUT;
        VkResult queueSubmit(VkQueue, uint, const(VkSubmitInfo)*, VkFence)
            @safe pure nothrow @nogc => assert(false, "no submit failed");
    }
    static struct TimeoutContext { TimeoutDevice device; VkQueue queue; }
    TimeoutContext vk;
    cast(void) sync.waitForFrame(vk, 0);
    assert(!sync.presentationCompletionKnown, "a timed-out fence provides no completion proof");
    sync.frameCompleted(0);
    assert(sync.presentationCompletionKnown && sync.completedPresentEpoch == 100
        && sync.completedPresentEpoch < sync.epoch,
        "a completed acquire cannot prove a later rejected present has finished");
    // A recreated swapchain's initial images have not been presented yet.
    sync.forgetImages();
    sync.epoch = 101;
    sync.noteSubmit(0);
    sync.frameCompleted(0);
    assert(sync.completedPresentEpoch == 100);
    sync.notePresent(0);
    sync._frame = 1;
    sync.noteSubmit(0); // delayed older proof
    sync._frame = 0;
    sync.epoch = 102;
    sync.noteSubmit(0);
    sync.frameCompleted(0);
    sync.frameCompleted(1);
    assert(sync.completedPresentEpoch == 102, "late completions cannot move retirement backwards");
}

@("vulkan_wsi.frame.suboptimalFinishesTheFrameOutOfDateAbandonsIt")
@safe pure nothrow @nogc unittest
{
    with (VkResult)
    {
        assert(decideAcquire(VK_SUCCESS) == AcquireDecision(proceed: true));

        // The whole reason this is a function and not an `if`. Suboptimal
        // signalled the semaphore, so the frame must be finished — bailing
        // here leaves a signalled semaphore nothing will ever wait on, and the
        // loop hangs on the next acquire rather than failing where the bug is.
        const suboptimal = decideAcquire(VK_SUBOPTIMAL_KHR);
        assert(suboptimal.proceed, "a suboptimal acquire still handed us an image");
        assert(suboptimal.recreate);

        // Out of date signalled nothing: there is no frame to finish.
        const stale = decideAcquire(VK_ERROR_OUT_OF_DATE_KHR);
        assert(!stale.proceed && stale.recreate && !stale.failed);
    }
}

@("vulkan_wsi.frame.timeoutIsNeitherAFrameNorAFailure")
@safe pure nothrow @nogc unittest
{
    with (VkResult)
    {
        // Reachable only with a finite timeout, and it means "no image yet".
        // Treating it as failure kills a loop that is merely running ahead.
        assert(decideAcquire(VK_TIMEOUT).idle);
        assert(decideAcquire(VK_NOT_READY).idle);

        // A real error is neither idle nor a rebuild.
        const lost = decideAcquire(VK_ERROR_DEVICE_LOST);
        assert(lost.failed && !lost.proceed && !lost.recreate && !lost.idle);
        assert(decideAcquire(VK_ERROR_OUT_OF_DEVICE_MEMORY).failed);

        // A lost surface is a rebuild rather than a hard failure: the window
        // may simply have been reparented.
        assert(decideAcquire(VK_ERROR_SURFACE_LOST_KHR).recreate);
    }
}

@("vulkan_wsi.frame.frameSlotsWrapIndependentlyOfImageCount")
@safe pure nothrow unittest
{
    // Frame slots and images are counted separately on purpose: three images
    // with two frames in flight is the ordinary desktop case, and it is
    // exactly the case where a per-frame `renderFinished` would alias.
    FrameSync sync;
    sync._imageAvailable = new VkSemaphore[2];
    sync._inFlight = new VkFence[2];
    sync._renderFinished = new VkSemaphore[3];
    sync._imageGuard = new VkFence[3];

    assert(sync.framesInFlight == 2);
    assert(sync.imageCount == 3);

    assert(sync.frame == 0);
    sync.advance();
    assert(sync.frame == 1);
    sync.advance();
    assert(sync.frame == 0, "frame slots wrap at framesInFlight, not at imageCount");
}

@("vulkan_wsi.frame.waitAllOnEmptySyncIsANoOp")
@system nothrow unittest
{
    // First rebuild, or a destroy that already ran: no fences, so no device
    // call. A null device would be a crash if this waited unconditionally.
    VulkanContext vk;
    FrameSync sync;
    const r = sync.waitAll(vk);
    assert(!r.hasError);
}

@("vulkan_wsi.frame.finishedWithinTellsATimeoutFromAFailure")
@system nothrow unittest
{
    // A device whose fences answer whatever `answer` holds.
    static struct Fake
    {
        static VkResult answer;
        static ulong asked;
        static struct Device
        {
            VkDevice device;
            extern (System) static VkResult wait(VkDevice, uint, const(VkFence)*, VkBool32,
                ulong timeout) nothrow @nogc
            {
                asked = timeout;
                return answer;
            }
            auto waitForFences = &wait;
            VkResult queueSubmit(VkQueue, uint, const(VkSubmitInfo)*, VkFence)
                @safe pure nothrow @nogc => assert(false, "no submit failed");
        }
        Device device;
        VkQueue queue;
    }

    Fake vk;
    FrameSync sync;
    assert(sync.finishedWithin(vk, 5).value, "nothing in flight has finished");
    sync._inFlight = new VkFence[2];
    Fake.answer = VkResult.VK_SUCCESS;
    assert(sync.finishedWithin(vk, 7).value && Fake.asked == 7);
    Fake.answer = VkResult.VK_TIMEOUT;
    const late = sync.finishedWithin(vk, 7);
    assert(!late.hasError && !late.value, "a timeout is no failure, and not finished");
    Fake.answer = VkResult.VK_ERROR_DEVICE_LOST;
    const lost = sync.finishedWithin(vk, 7);
    assert(lost.hasError && lost.error == VkResult.VK_ERROR_DEVICE_LOST);
}

@("vulkan_wsi.frame.forgetImagesClearsGuardsAndKeepsTheSlots")
@system nothrow unittest
{
    FrameSync sync;
    sync._inFlight = new VkFence[2];
    sync._imageGuard = new VkFence[3];
    sync._imageGuard[0] = cast(VkFence) 1;
    sync._imageGuard[2] = cast(VkFence) 2;

    sync.forgetImages();
    assert(sync._imageGuard.length == 3);
    foreach (g; sync._imageGuard)
        assert(g is null);
    assert(sync.framesInFlight == 2, "frame slots are not the images");
}

@("vulkan_wsi.frame.hasRetiredTracksTheRetiredList")
@safe nothrow unittest
{
    FrameSync sync;
    assert(!sync.hasRetired);
    sync._retired = new VkSemaphore[2];
    assert(sync.hasRetired);
    sync._retired = null;
    assert(!sync.hasRetired);
}

@("vulkan_wsi.frame.destroyIsIdempotentOnAHalfBuiltSync")
@system nothrow unittest
{
    // `create` tears down its own partial state on the first failed call, and
    // the caller may destroy again afterwards. With a null device there is
    // nothing to release and it must simply return.
    VulkanContext vk;
    FrameSync sync;
    sync.destroy(vk);
    sync.destroy(vk);
    assert(sync.framesInFlight == 0);
    assert(sync.imageCount == 0);
}

version (unittest)
{
    // A device that only counts the semaphores destroyed on it.
    private struct CountingDevice
    {
        VkDevice device = cast(VkDevice) cast(void*) 1;
        extern (C) void function(VkDevice, VkSemaphore, const(VkAllocationCallbacks)*) nothrow
            destroySemaphore = &countDestroyedSemaphore;
    }

    private struct CountingVk
    {
        CountingDevice device;
    }

    private __gshared size_t destroyedSemaphores;

    private extern (C) void countDestroyedSemaphore(VkDevice, VkSemaphore s, const(VkAllocationCallbacks)*)
        nothrow
    {
        if (s !is null)
            ++destroyedSemaphores;
    }
}

@("vulkan_wsi.frame.reapThroughTakesOnlyWhatIsOldEnough")
@system nothrow unittest
{
    // Two resizes' worth of semaphores, three then two, at epochs 4 and 5.
    FrameSync sync;
    CountingVk vk;
    destroyedSemaphores = 0;
    foreach (i, epoch; [4UL, 4, 4, 5, 5])
    {
        sync._retired ~= cast(VkSemaphore) cast(void*)(i + 1);
        sync._retiredAt ~= epoch;
    }
    sync.reapThrough(vk, 4);
    assert(destroyedSemaphores == 3 && sync._retired.length == 2 && sync._retiredAt == [5, 5]);
    sync.reapThrough(vk, 4);
    assert(destroyedSemaphores == 3);
    sync.reapThrough(vk, 5);
    assert(destroyedSemaphores == 5 && !sync.hasRetired);
}

version (unittest)
{
    // A device that counts what it makes and destroys, and can run out of
    // semaphores. Thread-local, like the other fakes here.
    private size_t ownedMade, ownedDestroyed, semaphoresLeft;

    private extern (C) nothrow
    {
        VkResult countedSemaphore(VkDevice, const(VkSemaphoreCreateInfo)*,
            const(VkAllocationCallbacks)*, VkSemaphore* made)
        {
            if (semaphoresLeft == 0)
                return VkResult.VK_ERROR_OUT_OF_HOST_MEMORY;
            --semaphoresLeft;
            *made = cast(VkSemaphore) cast(void*) (0x100 + ++ownedMade);
            return VkResult.VK_SUCCESS;
        }

        VkResult countedFence(VkDevice, const(VkFenceCreateInfo)*,
            const(VkAllocationCallbacks)*, VkFence* made)
        {
            *made = cast(VkFence) cast(void*) (0x100 + ++ownedMade);
            return VkResult.VK_SUCCESS;
        }

        void countedSemaphoreGone(VkDevice, VkSemaphore, const(VkAllocationCallbacks)*)
        {
            ++ownedDestroyed;
        }

        void countedFenceGone(VkDevice, VkFence, const(VkAllocationCallbacks)*)
        {
            ++ownedDestroyed;
        }
    }

    private struct OwningVk
    {
        static struct Device
        {
            VkDevice device = cast(VkDevice) cast(void*) 1;
            typeof(&countedSemaphore) createSemaphore = &countedSemaphore;
            typeof(&countedFence) createFence = &countedFence;
            typeof(&countedSemaphoreGone) destroySemaphore = &countedSemaphoreGone;
            typeof(&countedFenceGone) destroyFence = &countedFenceGone;
            extern (C) VkResult function(VkQueue) nothrow queueWaitIdle;
        }

        Device device;
        VkQueue queue;
    }
}

@("vulkan_wsi.frame.setImages.aFailureDropsNothing")
@system nothrow unittest
{
    // A rebuild runs out of semaphores half way, and the next one succeeds:
    // whatever was made in between is destroyed once.
    OwningVk vk;
    FrameSync sync;
    ownedMade = ownedDestroyed = 0;
    semaphoresLeft = size_t.max;
    assert(!sync.setImages(vk, 3).hasError);
    assert(sync.imageCount == 3 && ownedMade == 2 + 2 + 3);

    semaphoresLeft = 1;
    assert(sync.setImages(vk, 3).hasError);
    assert(sync.framesInFlight == 2 && sync.imageCount == 0);

    semaphoresLeft = size_t.max;
    assert(!sync.setImages(vk, 2).hasError);
    assert(sync.imageCount == 2);
    sync.destroy(vk);
    assert(ownedMade == ownedDestroyed);
}
