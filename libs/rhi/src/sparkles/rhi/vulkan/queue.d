/**
Timelines, submissions and device loss
($(LINK2 ../../../../../docs/specs/rhi/submission.md, submission), RHQ1 to
RHQ16; $(LINK2 ../../../../../docs/specs/rhi/backends.md, backends), RHB18).

Every counter the driver gives passes `observe`, and every submission ends in
`sparkles.rhi.observation.settle`: what may be reported of a point, and what a
failed call means, is decided there and nowhere else.
*/
module sparkles.rhi.vulkan.queue;

import core.time : Duration, MonoTime, msecs;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.host : Inside, make, makeArray, Pinned, unmake, unmakeArray, Uses;
import sparkles.rhi.observation : NativeResult, Outcome, Reading, settle;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.flags : VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

// ---------------------------------------------------------------------------
// Timelines

Timeline* createTimeline(Device* device, uint queue, ulong initial)
{
    const pinned = Pinned.enter();
    auto d = st(device);
    enum call = "createTimeline";
    if (isLost!"admission"(*d))
        return lostNull!Timeline(*d, call);
    if (queue >= d.queues.length || initial > maxTimelineValue)
        return refused!Timeline(*d, call, GpuError.invalidArgument, "no such queue, or too great an initial value");
    auto state = make!TimelineState();
    auto part = make!NativeTimeline();
    const room = state !is null && part !is null;
    auto error = room ? GpuError.none : GpuError.outOfMemory;
    if (room)
    {
        auto type = vkInfo(VkSemaphoreTypeCreateInfo(semaphoreType: VK_SEMAPHORE_TYPE_TIMELINE, initialValue: initial));
        auto info = vkInfo(VkSemaphoreCreateInfo(pNext: &type));
        error = creationError(*d, native!"CreateSemaphore"(*d, d.handle, &info, null, &part.semaphore),
            "vkCreateSemaphore");
    }
    else
        cast(void) hostFull!Timeline(*d, call);
    if (error != GpuError.none)
    {
        unmake(part);
        unmake(state);
        return null;
    }
    part.part.release = &releaseTimeline;
    state.device = d;
    state.native = part;
    state.queue = queue;
    state.counter.start(initial);
    NativePlatform.store!(Order.release)(state.accepted, initial);
    NativePlatform.store!(Order.release)(state.signalling, initial);
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    link(*d, state, pinned);
    return cast(Timeline*) state;
}

private void releaseTimeline(ref DeviceState d, NativePart* part)
{
    auto timeline = cast(NativeTimeline*) part;
    native!"DestroySemaphore"(d, d.handle, timeline.semaphore, null);
    unmake(timeline);
}

void destroyTimeline(Timeline* timeline)
{
    auto t = st(timeline);
    if (t is null)
        return;
    const pinned = Pinned.enter();
    auto d = t.device;
    // On a lost device a call may still be on its way out (RHQ16).
    t.uses.drain();
    unlink(*d, t, pinned);
    releaseNative(*d, &t.native.part, pinned);
    unmake(t);
}

/// Reads `t`'s counter and judges it (RHQ14, RHB18). `none` says that `value`
/// may be reported.
private GpuError observe(ref DeviceState d, ref TimelineState t, out ulong value)
{
    ulong read;
    const result = native!"GetSemaphoreCounterValue"(d, d.handle, t.native.semaphore, &read);
    if (result != VK_SUCCESS)
        return mapFailure(d, result, "vkGetSemaphoreCounterValue");
    pass!"counterRead"(d);
    act!"judging"(d, before: true);
    const judged = t.counter.judge(read, d.loss);
    act!"judging"(d, before: false);
    if (judged == Reading.lost)
        return GpuError.deviceLost;
    value = read;
    return GpuError.none;
}

GpuError queryTimeline(Timeline* timeline, out ulong value)
{
    auto t = st(timeline);
    if (t is null)
        return GpuError.invalidArgument;
    auto d = t.device;
    const inside = enter(*d, t.uses);
    if (inside.lost)
        return GpuError.deviceLost;
    return observe(*d, *t, value);
}

/// How long a native wait may run before it looks for a loss that another
/// thread observed (RHQ5).
private enum Duration waitSlice = 20.msecs;

GpuError waitTimeline(TimelinePoint point, Duration timeout)
{
    auto t = st(point.timeline);
    if (t is null)
        return GpuError.invalidArgument;
    // A negative timeout polls. Subtracting from the least one would wrap.
    if (timeout < Duration.zero)
        timeout = Duration.zero;
    auto d = t.device;
    const inside = enter(*d, t.uses);
    if (inside.lost)
        return GpuError.deviceLost;

    const start = MonoTime.currTime;
    Duration elapsed()
    {
        const took = MonoTime.currTime - start;
        version (RhiTestHooks)
            if (d.hooks !is null)
                return d.hooks.laterBy(took);
        return took;
    }

    for (;;)
    {
        const unlimited = timeout == Duration.max;
        const left = unlimited ? timeout : timeout - elapsed;
        const slice = left < waitSlice ? left : waitSlice;
        const argument = nativeTimeout(slice);
        version (RhiTestHooks)
            if (d.hooks !is null)
                d.hooks.noteWait(cast(ulong) t.native.semaphore, argument, nativeTimeout(left), left);
        auto info = vkInfo(VkSemaphoreWaitInfo(semaphoreCount: 1, pSemaphores: &t.native.semaphore,
            pValues: &point.value));
        const result = native!"WaitSemaphores"(*d, d.handle, &info, argument);
        pass!"waitReturned"(*d);
        if (result == VK_TIMEOUT)
        {
            if (isLost!"afterSlice"(*d))
                return GpuError.deviceLost;
            if (!unlimited && left <= waitSlice)
                return GpuError.timeout;
            continue;
        }
        if (result != VK_SUCCESS)
            return mapFailure(*d, result, "vkWaitSemaphores");
        // A success is no proof by itself: a driver may give it because the
        // device was lost (RHB18).
        ulong value;
        if (const error = observe(*d, *t, value))
            return error;
        if (value < point.value)
        {
            d.loss.set();
            d.diagnostics.report("vkWaitSemaphores succeeded below its value; the device is lost");
            return GpuError.deviceLost;
        }
        return GpuError.none;
    }
}

// ---------------------------------------------------------------------------
// Submissions

/// Sizes what a queue's submissions are written into.
bool resize(ref QueueState queue, QueueReservation size)
{
    bool a, b;
    auto buffers = makeArray!VkCommandBufferSubmitInfo(size.commandBuffers, a);
    auto waits = makeArray!VkSemaphoreSubmitInfo(size.waits, b);
    if (!a || !b)
    {
        unmakeArray(buffers);
        unmakeArray(waits);
        return false;
    }
    unmakeArray(queue.buffers);
    unmakeArray(queue.waits);
    queue.buffers = buffers;
    queue.waits = waits;
    return true;
}

GpuError reserveQueue(Device* device, uint queueIndex, QueueReservation size)
{
    const pinned = Pinned.enter();
    auto d = st(device);
    if (isLost!"admission"(*d))
        return GpuError.deviceLost;
    if (queueIndex >= d.queues.length)
    {
        d.diagnostics.report("reserveQueue: no such queue");
        return GpuError.invalidArgument;
    }
    auto queue = &d.queues[queueIndex];
    auto held = lockQueue(*d, *queue, pinned);
    if (resize(*queue, size))
        return GpuError.none;
    d.diagnostics.report("reserveQueue: the host has no room for the reservation");
    return GpuError.outOfMemory;
}

/// What a submission names: its timelines, and the pools of its buffers.
private struct Named
{
    const(SubmitDesc)* desc;

    void each(scope void delegate(ref Uses) nothrow @nogc visit) @system nothrow @nogc
    {
        if (desc.completion.timeline !is null)
            visit(st(cast(Timeline*) desc.completion.timeline).uses);
        foreach (ref wait; desc.waits)
            if (wait.timeline !is null)
                visit(st(cast(Timeline*) wait.timeline).uses);
        foreach (buffer; desc.commandBuffers)
            if (buffer !is null)
                visit(st(cast(CommandBuffer*) buffer).pool.uses);
    }
}

GpuError submit(Device* device, ref const SubmitDesc desc, uint queueIndex)
{
    const pinned = Pinned.enter();
    auto d = st(device);
    // Everything named is in use until the call returns (RHQ16).
    const inside = enterAll(*d, Named(&desc));
    if (inside.lost)
        return GpuError.deviceLost;
    auto completion = st(cast(Timeline*) desc.completion.timeline);
    bool lacksOne = completion is null;
    foreach (ref wait; desc.waits)
        lacksOne |= wait.timeline is null;
    foreach (buffer; desc.commandBuffers)
        lacksOne |= buffer is null;
    if (queueIndex >= d.queues.length || lacksOne)
    {
        d.diagnostics.report("submit: ", lacksOne ? "a null handle" : "no such queue");
        return GpuError.invalidArgument;
    }
    auto queue = &d.queues[queueIndex];
    pass!"submitAdmitted"(*d);

    auto held = lockQueue(*d, *queue, pinned);
    const value = desc.completion.value;
    if (completion.device !is d || completion.queue != queue.index
        || value <= NativePlatform.load!(Order.acquire)(completion.accepted) || value > maxTimelineValue)
    {
        d.diagnostics.report("submit: the completion point is not a new value of a timeline of this queue");
        return GpuError.invalidArgument;
    }
    // Announced before the pending waits are read, as a wait is before this is
    // (RHQ3): of two threads that go past the step together, one is told.
    NativePlatform.store!(Order.seqCst)(completion.signalling, value);
    scope (exit)
        NativePlatform.store!(Order.seqCst)(completion.signalling,
            NativePlatform.load!(Order.acquire)(completion.accepted));
    if (const error = checkStep(*d, *completion, value, pinned))
        return error;
    if (const error = checkArguments(*d, desc, *queue))
        return error;
    if (const error = announceWaits(*d, desc, *queue, completion, pinned))
        return error;
    // All the arguments are in order, so what the buffers carry decides (RHC11).
    auto outcome = firstFailure(*d, desc, *queue);
    if (outcome == GpuError.none)
        outcome = hand(*d, desc, *queue, *completion);
    if (outcome != GpuError.none && outcome != GpuError.deviceLost)
        withdrawWaits(*d, desc, *queue, completion, pinned);
    return outcome;
}

/// Whether signalling `value` goes at most `maxTimelineStep` past the counter
/// of `t` and past every wait for `t` that may be pending (RHQ3).
private GpuError checkStep(ref DeviceState d, ref TimelineState t, ulong value, ref const Pinned pinned)
{
    bool far(ulong from) => value > from && value - from > d.caps.maxTimelineStep;

    // What the host knows may be long past: ask the driver before refusing.
    if (far(t.counter.greatestObserved))
    {
        ulong current;
        if (const error = observe(d, t, current))
            return error;
        if (far(current))
        {
            d.diagnostics.report("submit: the completion point is more than maxTimelineStep ahead");
            return GpuError.invalidArgument;
        }
    }
    // Half way there is time to learn what has completed: the record of the
    // waits follows the GPU only when it is asked to.
    const lowest = t.waits.lowest;
    if (value > lowest && value - lowest > d.caps.maxTimelineStep / 2)
    {
        GpuError error;
        auto held = registry(d, pinned);
        t.waits.settle((ref waiter) {
            ulong current;
            if (!waiter.done && error == GpuError.none)
                error = observe(d, *waiter.completion, current);
            return waiter.done;
        });
        if (error != GpuError.none)
            return error;
        if (far(t.waits.lowest))
        {
            d.diagnostics.report("submit: the completion point is more than maxTimelineStep past a wait that may still be pending");
            return GpuError.invalidArgument;
        }
    }
    return GpuError.none;
}

/// Writes `desc`'s waits down with the timelines they are for, unless one lags
/// a pending value of its timeline by more than `maxTimelineStep` (RHQ3).
private GpuError announceWaits(ref DeviceState d, ref const SubmitDesc desc, ref QueueState queue,
    TimelineState* completion, ref const Pinned pinned)
{
    if (desc.waits.length == 0)
        return GpuError.none;
    bool lags;
    {
        auto held = registry(d, pinned);
        foreach (ref wait; desc.waits)
        {
            auto t = st(cast(Timeline*) wait.timeline);
            t.waits.add(queue.index, completion, desc.completion.value, wait.value);
            const pending = NativePlatform.load!(Order.seqCst)(t.signalling);
            lags |= pending > wait.value && pending - wait.value > d.caps.maxTimelineStep;
        }
        // Before anyone else sees them: the signal this lags would be refused
        // for a wait that is refused for the signal.
        if (lags)
            dropWaits(desc, queue, completion);
    }
    if (!lags)
        return GpuError.none;
    d.diagnostics.report("submit: a wait more than maxTimelineStep behind its timeline");
    return GpuError.invalidArgument;
}

/// Takes them back from a submission that is refused.
private void withdrawWaits(ref DeviceState d, ref const SubmitDesc desc, ref QueueState queue,
    TimelineState* completion, ref const Pinned pinned)
{
    if (desc.waits.length == 0)
        return;
    auto held = registry(d, pinned);
    dropWaits(desc, queue, completion);
}

/// ditto, with the registry's lock held
private void dropWaits(ref const SubmitDesc desc, ref QueueState queue, TimelineState* completion)
{
    foreach (ref wait; desc.waits)
        st(cast(Timeline*) wait.timeline).waits.remove(queue.index, completion, desc.completion.value);
}

/// What every build refuses of a submission's waits and buffers (RHG1).
private GpuError checkArguments(ref DeviceState d, ref const SubmitDesc desc, ref QueueState queue)
{
    foreach (ref wait; desc.waits)
    {
        auto t = st(cast(Timeline*) wait.timeline);
        // Accepted, or reached though its `submit` has yet to say so (RHQ3).
        if (t.device !is &d || (wait.value > NativePlatform.load!(Order.acquire)(t.accepted)
            && !t.counter.hasReached(wait.value)))
        {
            d.diagnostics.report("submit: a wait for a point no accepted submission signals");
            return GpuError.invalidArgument;
        }
    }

    GpuError error;
    size_t seen;
    foreach (handle; desc.commandBuffers)
    {
        auto buffer = st(cast(CommandBuffer*) handle);
        // An overflow buffer has a pool and no state (RHC11).
        if (buffer.pool.device !is &d || buffer.pool.queue != queue.index
            || (!buffer.isOverflow && (buffer.named || buffer.phase != BufferPhase.executable)))
        {
            d.diagnostics.report("submit: a command buffer of another queue, not ended, or submitted already");
            error = GpuError.invalidArgument;
            break;
        }
        buffer.named = !buffer.isOverflow;
        ++seen;
    }
    foreach (handle; desc.commandBuffers[0 .. seen])
        st(cast(CommandBuffer*) handle).named = false;
    return error;
}

/// The error of the first buffer that has one, an overflow buffer's included
/// (RHC11), or else of what the queue has no room for (RHG8).
private GpuError firstFailure(ref DeviceState d, ref const SubmitDesc desc, ref QueueState queue)
{
    foreach (handle; desc.commandBuffers)
        if (const error = st(cast(CommandBuffer*) handle).poison)
            return error;
    if (desc.commandBuffers.length <= queue.buffers.length && desc.waits.length <= queue.waits.length)
        return GpuError.none;
    d.diagnostics.report("submit: more than the queue reserved; see reserveQueue");
    return GpuError.outOfMemory;
}

/// The native submission of a checked `desc`, and its outcome (RHQ14, RHQ16).
private GpuError hand(ref DeviceState d, ref const SubmitDesc desc, ref QueueState queue, ref TimelineState completion)
{
    foreach (i, handle; desc.commandBuffers)
        queue.buffers[i] = vkInfo(VkCommandBufferSubmitInfo(commandBuffer: st(cast(CommandBuffer*) handle).handle));
    // Every stage, since RHS5's reach rests on the whole scope (RHB1).
    static VkSemaphoreSubmitInfo semaphoreInfo(ref const TimelinePoint point)
        => vkInfo(VkSemaphoreSubmitInfo(semaphore: st(cast(Timeline*) point.timeline).native.semaphore,
            value: point.value, stageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT));
    foreach (i, ref wait; desc.waits)
        queue.waits[i] = semaphoreInfo(wait);
    auto signal = semaphoreInfo(desc.completion);
    auto info = vkInfo(VkSubmitInfo2(waitSemaphoreInfoCount: cast(uint) desc.waits.length,
        pWaitSemaphoreInfos: queue.waits.ptr, commandBufferInfoCount: cast(uint) desc.commandBuffers.length,
        pCommandBufferInfos: queue.buffers.ptr, signalSemaphoreInfoCount: 1, pSignalSemaphoreInfos: &signal));
    pass!"submitReserved"(d);

    const value = desc.completion.value;
    auto made = NativeResult.notMade;
    auto result = cast(VkResult) VK_SUCCESS;
    completion.counter.recordHanded(value);
    if (!isLost!"beforeNative"(d))
    {
        pass!"submitEntering"(d);
        result = native!"QueueSubmit2"(d, queue.handle, 1u, &info, cast(VkFence) null);
        made = submissionResult(result);
        pass!"submitReturned"(d);
    }

    final switch (settle(made, value, completion.counter, d.loss))
    {
    case Outcome.accepted:
        if (made != NativeResult.accepted)
            d.diagnostics.report("vkQueueSubmit2 failed after its point was reached; the device is lost");
        publish(d, desc, completion);
        return GpuError.none;
    case Outcome.rejected:
        d.diagnostics.report("vkQueueSubmit2: out of memory");
        return GpuError.outOfMemory;
    case Outcome.uncertain:
        if (made == NativeResult.lost)
            lose(d, "vkQueueSubmit2", result);
        publish(d, desc, completion);
        return GpuError.deviceLost;
    }
}

/// The work is pending, or must be taken to be.
private void publish(ref DeviceState d, ref const SubmitDesc desc, ref TimelineState completion)
{
    foreach (handle; desc.commandBuffers)
        st(cast(CommandBuffer*) handle).phase = BufferPhase.accepted;
    NativePlatform.store!(Order.release)(completion.accepted, desc.completion.value);
    note(d, "publish", cast(ulong) completion.native.semaphore);
}

// ---------------------------------------------------------------------------
// Idle, loss and the drain

GpuError waitIdle(Device* device)
{
    auto d = st(device);
    if (d.phase != Phase.undrained)
        return GpuError.deviceLost;
    const lostBefore = isLost!"idleBegins"(*d);
    const result = native!"DeviceWaitIdle"(*d, d.handle);
    switch (submissionResult(result))
    {
    case NativeResult.accepted:
        break;
    case NativeResult.outOfMemory:
        d.diagnostics.report("vkDeviceWaitIdle: out of memory");
        return GpuError.outOfMemory;
    default:
        if (result != VK_ERROR_DEVICE_LOST)
        {
            d.diagnostics.report("vkDeviceWaitIdle failed, which establishes no drain");
            return GpuError.driverError;
        }
        lose(*d, "vkDeviceWaitIdle", result);
        return drain(*d);
    }
    if (isLost!"idleEnds"(*d) || lostBefore)
        return drain(*d);
    // A success is an observation only once every counter confirms it (RHB18).
    for (auto t = d.timelines; t !is null; t = t.next)
    {
        ulong value;
        if (const error = observe(*d, *t, value))
            return error == GpuError.deviceLost ? drain(*d) : error;
        if (value < NativePlatform.load!(Order.acquire)(t.accepted))
        {
            d.loss.set();
            d.diagnostics.report("vkDeviceWaitIdle succeeded below an accepted value; the device is lost");
            return drain(*d);
        }
    }
    return GpuError.none;
}

/// The driver runs no more work of a lost device: what was deferred may go.
private GpuError drain(ref DeviceState d)
{
    if (d.leaveUndrained(Phase.drained))
        drainDeferred(d);
    return GpuError.deviceLost;
}

bool quarantineDevice(Device* device)
{
    auto d = st(device);
    const pinned = Pinned.enter();
    auto held = registry(*d, pinned);
    return quarantine(*d);
}

/// ditto: with the registry's lock held
bool quarantine(ref DeviceState d)
{
    if (!isLost!"quarantining"(d) || !d.leaveUndrained(Phase.quarantined))
    {
        d.diagnostics.report("quarantineDevice: the device is not lost, or its drain is settled");
        return d.phase == Phase.quarantined;
    }
    // The native objects live on for good; only what the host knew of them goes.
    while (d.firstDeferred !is null)
    {
        auto part = d.firstDeferred;
        d.firstDeferred = part.next;
        dropNative(part);
    }
    d.lastDeferred = null;
    return true;
}

DeviceStatus statusOf(ref DeviceState d)
{
    const phase = d.phase;
    return DeviceStatus(lost: isLost!"status"(d), drained: phase == Phase.drained,
        quarantined: phase == Phase.quarantined);
}
