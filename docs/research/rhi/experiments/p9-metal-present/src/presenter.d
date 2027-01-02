/**
A presenter over a `CAMetalLayer` with Metal 4: RHW1–RHW9 as far as Metal can
keep them, and the README's "Proposed contract for Q8" where it cannot.

What replaces Vulkan's machinery:

$(UL
$(LI The layer is the window's, not the device's. Attaching a device sets
    `layer.device`; there is no surface and no swapchain object to retire.)
$(LI `nextDrawable` blocks, and the only timeout it has is one second. A helper
    thread makes the call, and an acquire waits for the helper's answer for
    as long as its own timeout says. An answer that comes late waits for the
    next acquire.)
$(LI An acquisition owes nothing: a drawable released unpresented goes back to
    the layer. So a discard submits nothing.)
$(LI Once `present` is called the system holds the drawable until its
    submission ends, so the presenter lets go at once. A drawable submitted and
    not presented has no other holder: released early, the layer hands out its
    texture while the GPU still writes it. The presenter keeps that one until
    the submission is observed.))
*/
module presenter;

import core.atomic : atomicFence, atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;

import sparkles.base.sync.interruptible_mutex : WaitStatus;
import sparkles.base.sync.semaphore : Semaphore;

import layer;
import nga;
import nga.metal.bindings;
import nga.metal.state : st;
import rig : metalOf, nowMs, queueOf, Target;

/// What an acquire answers. Metal reports no out-of-date or lost surface.
enum AcquireStatus : ubyte
{
    ok,
    paused,
    timeout,
    deviceLost,
    invalidArgument,
}

/// RHW9's presentation outcome, less the four answers Metal never gives
/// (suboptimal, out of date, surface lost, failed to enqueue).
enum PresentOutcome : ubyte
{
    /// Handed to the window system. Whether it was shown is not known here.
    enqueued,
    notAttempted,
    deviceLost,
}

/// What destruction did with the native state (RHW7).
enum Destroyed : ubyte
{
    released,
    parked,
}

struct PresentResult
{
    GpuError submission;
    PresentOutcome presentation;
}

/// A drawable, leased for one submission.
struct Lease
{
    RenderView* view;
    Texture* texture;
    Uint32x2 extent;
    ulong generation; /// counts the layer's configurations
    ulong serial; /// counts acquisitions
}

struct PresenterDesc
{
    uint drawables = 3; /// `maximumDrawableCount`: 2 or 3
    bool displaySync = true;
    bool readable = false; /// not `framebufferOnly`
}

/// Counters a run reports.
struct PresenterStats
{
    ulong acquired, enqueued, discarded, notAttempted, timeouts, lateAnswers, staleAnswers, refusals, configurations;
}

/// The thread that calls `nextDrawable`.
private final class Helper
{
    CAMetalLayer layer;
    shared Semaphore ask, answered;
    shared bool quit;
    shared uint stallMs; /// debug hook
    CAMetalDrawable drawable; /// written before `answered`, read after it
    double tookMs; /// ditto
    Thread thread;

    this(CAMetalLayer layer)
    {
        this.layer = layer;
        thread = new Thread(&run).start();
    }

    private void run()
    {
        for (;;)
        {
            ask.acquire();
            if (atomicLoad(quit)) return;
            auto pool = AutoreleasePool.push();
            const t0 = nowMs();
            if (const stall = atomicLoad(stallMs))
            {
                atomicStore(stallMs, 0);
                Thread.sleep(stall.msecs);
            }
            auto d = layer.nextDrawable;
            if (d) d.retain();
            drawable = d;
            tookMs = nowMs() - t0;
            answered.release();
        }
    }
}

struct Presenter
{
    private enum size_t maxRecords = 8;

    private enum Phase : ubyte
    {
        free,
        leased, /// acquired, no accepted submission
        inFlight, /// its submission accepted, not observed; holds the drawable unless presented
    }

    private struct Record
    {
        Phase phase;
        CAMetalDrawable drawable;
        Target target;
        TimelinePoint point;
        ulong serial;
    }

    Device* device;
    PresenterStats stats;
    private CAMetalLayer layer;
    private MTLResidencySet residency;
    private Helper helper;
    private bool asked; /// a request the helper has not answered yet
    private ulong askedAt; /// the attachment that request was made for
    private ulong attachment; /// counts devices attached
    private Uint32x2 size;
    private PresenterDesc desc;
    private ulong generation, serial;
    private Thread owner;
    private Record[maxRecords] records;

    @disable this(this);

    /// RHW1: one presenter per layer, from the window's handle.
    GpuError create(Device* device, CAMetalLayer layer, PresenterDesc desc)
    {
        if (layer.device) return GpuError.driverError; // the window has a presenter: `invalidArgument`
        owner = Thread.getThis();
        this.layer = as!CAMetalLayer(layer.retain());
        this.desc = desc;
        helper = new Helper(layer);
        attach(device);
        return GpuError.none;
    }

    private void attach(Device* d)
    {
        device = d;
        layer.setDevice(metalOf(d));
        layer.setPixelFormat(MTLPixelFormat.bgra8Unorm);
        layer.setFramebufferOnly(!desc.readable);
        layer.setMaximumDrawableCount(desc.drawables);
        layer.setDisplaySyncEnabled(desc.displaySync);
        // The set belongs to the layer's current device: ask after setting it.
        residency = as!MTLResidencySet(layer.residencySet.retain());
        queueOf(d).addResidencySet(residency);
        size = Uint32x2(0, 0);
        ++generation;
        ++attachment;
    }

    private bool onOwner() => Thread.getThis() is owner;

    /// RHW2. `extent` is the window's size in pixels.
    AcquireStatus acquire(Uint32x2 extent, Duration timeout, out Lease lease)
    {
        if (!onOwner) return AcquireStatus.invalidArgument;
        if (!device || deviceLost(device)) return AcquireStatus.deviceLost;
        if (!extent.x || !extent.y) return AcquireStatus.paused;
        reclaim();
        if (extent != size)
        {
            // The layer ignores a size it cannot make, without a word.
            layer.setDrawableSize(CGSize(extent.x, extent.y));
            if (layer.drawableSize != CGSize(extent.x, extent.y)) return AcquireStatus.invalidArgument;
            size = extent;
            ++generation;
            ++stats.configurations;
        }
        // The program's own leases alone take every drawable: nothing can come.
        if (count(Phase.leased) >= desc.drawables)
        {
            ++stats.refusals;
            return AcquireStatus.timeout;
        }
        const now = MonoTime.currTime;
        const deadline = timeout >= MonoTime.max - now ? MonoTime.max : now + timeout;
        // The cleanup's wait: unpresented drawables that are still written.
        while (held >= desc.drawables)
        {
            const left = deadline - MonoTime.currTime;
            auto e = waitTimeline(oldestUnpresented.point, left > Duration.zero ? left.total!"nsecs" : 0);
            if (e == GpuError.deviceLost) return AcquireStatus.deviceLost;
            if (e != GpuError.none)
            {
                ++stats.timeouts;
                return AcquireStatus.timeout;
            }
            reclaim();
        }
        for (;;)
        {
            const late = asked;
            if (!asked)
            {
                helper.ask.release();
                asked = true;
                askedAt = attachment;
            }
            if (helper.answered.acquireUntil(deadline) != WaitStatus.ok)
            {
                ++stats.timeouts;
                return deviceLost(device) ? AcquireStatus.deviceLost : AcquireStatus.timeout;
            }
            asked = false;
            auto drawable = helper.drawable;
            helper.drawable = null;
            if (!drawable) // the layer's own one-second timeout: ask again
            {
                if (MonoTime.currTime < deadline) continue;
                ++stats.timeouts;
                return AcquireStatus.timeout;
            }
            if (late) ++stats.lateAnswers;
            auto target = Target(device, drawable.texture);
            if (target.extent != size || askedAt != attachment) // asked for before a resize or a new device
            {
                ++stats.staleAnswers;
                drawable.release();
                continue;
            }
            auto record = free();
            assert(record, "more drawables than records");
            *record = Record(Phase.leased, drawable, target, TimelinePoint.init, ++serial);
            ++stats.acquired;
            lease = Lease(record.target.renderView, record.target.handle, target.extent, generation, serial);
            return AcquireStatus.ok;
        }
    }

    /// Debug hook: the helper's next `nextDrawable` starts `ms` late.
    void stallHelper(uint ms) => atomicStore(helper.stallMs, ms);

    /**
    RHW4, RHW9: submits `submission` with the lease's drawable and presents it.
    `borrowed` false stands for a display the program could not lend.
    */
    PresentResult present(ref Lease lease, SubmitDesc submission, bool borrowed = true)
    {
        auto record = find(lease);
        assert(record, "the lease has ended");
        auto pool = AutoreleasePool.push();
        const error = submitExtended(device, submission, 0, record.drawable);
        if (error == GpuError.deviceLost)
        {
            lease = Lease.init;
            record.phase = Phase.inFlight; // uncertain: kept until the drain
            record.point = submission.completion;
            return PresentResult(error, PresentOutcome.deviceLost);
        }
        if (error != GpuError.none)
            return PresentResult(error, PresentOutcome.notAttempted); // the lease stays held
        lease = Lease.init;
        record.phase = Phase.inFlight;
        record.point = submission.completion;
        if (!borrowed)
        {
            ++stats.notAttempted;
            return PresentResult(GpuError.none, PresentOutcome.notAttempted);
        }
        record.drawable.present();
        record.drawable.release(); // the system's from here
        record.drawable = null;
        ++stats.enqueued;
        return PresentResult(GpuError.none, PresentOutcome.enqueued);
    }

    /// RHW9: an unsubmitted lease ends by a release, with no native submission.
    void discard(ref Lease lease)
    {
        auto record = find(lease);
        assert(record, "the lease has ended");
        drop(*record);
        ++stats.discarded;
        lease = Lease.init;
    }

    /// Releases the drawables whose submissions are observed complete.
    void reclaim()
    {
        foreach (ref record; records)
            if (record.phase == Phase.inFlight)
            {
                ulong value;
                if (queryTimeline(record.point.semaphore, value) == GpuError.none && value >= record.point.value)
                    drop(record);
            }
    }

    /**
    RHW7: releases the native state, or parks it with a lost device that is not
    drained. Joins the helper, which may be inside `nextDrawable` for up to the
    second that call may take.
    */
    Destroyed destroy(out double helperMs)
    {
        const t0 = nowMs();
        atomicStore(helper.quit, true);
        helper.ask.release();
        helper.thread.join();
        helperMs = nowMs() - t0;
        if (asked && helper.drawable) helper.drawable.release();
        helper = null;
        asked = false;
        if (!device) // detached
        {
            layer.release();
            return Destroyed.released;
        }
        if (!deviceLost(device))
            foreach (ref record; records)
                if (record.phase == Phase.inFlight)
                    waitTimeline(record.point);
        if (deviceLost(device) && !deviceDrained(device))
            return Destroyed.parked;
        releaseNative();
        layer.release();
        return Destroyed.released;
    }

    /// RHW7: releases what `destroy` parked. `deviceLost` before the drain.
    GpuError releaseParked()
    {
        if (!deviceDrained(device)) return GpuError.deviceLost;
        releaseNative();
        layer.release();
        return GpuError.none;
    }

    /// RHW7: attaches the same layer to a new device, after the old one's drain.
    GpuError reattach(Device* next)
    {
        if (device)
        {
            if (!deviceDrained(device)) return GpuError.deviceLost;
            releaseNative();
        }
        attach(next);
        return GpuError.none;
    }

    private void releaseNative()
    {
        foreach (ref record; records)
            if (record.phase != Phase.free)
                drop(record);
        queueOf(device).removeResidencySet(residency);
        residency.release();
        residency = null;
        layer.setDevice(null);
        device = null;
    }

    private void drop(ref Record record)
    {
        if (record.drawable) record.drawable.release();
        record = Record.init;
    }

    private size_t count(Phase phase) const
    {
        size_t n;
        foreach (ref record; records) n += record.phase == phase;
        return n;
    }

    /// Drawables only the presenter keeps.
    private size_t held()
    {
        size_t n;
        foreach (ref record; records) if (record.phase != Phase.free && record.drawable) ++n;
        return n;
    }

    private Record* oldestUnpresented()
    {
        Record* oldest;
        foreach (ref record; records)
            if (record.phase == Phase.inFlight && record.drawable && (!oldest || record.serial < oldest.serial))
                oldest = &record;
        return oldest;
    }

    private Record* free()
    {
        foreach (ref record; records)
            if (record.phase == Phase.free) return &record;
        return null;
    }

    private Record* find(in Lease lease)
    {
        foreach (ref record; records)
            if (record.phase == Phase.leased && record.serial == lease.serial) return &record;
        return null;
    }
}
