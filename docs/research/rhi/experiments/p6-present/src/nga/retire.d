/**
P6: retiring memory at a timeline point, and cancelling work that joins.

`sparkles:image` asks of the RHI that a submission never outlive the memory
it reads, and that cancelling one is a point that $(I joins): it returns
only once the GPU is done with the memory, so the caller may then free it.
The GPU cannot abandon a submission once queued; what the RHI can give is

$(UL
$(LI a timeline point per submission (the model has one already:
    `SubmitDesc.completion`),)
$(LI a queue of releases, each run once its point is reached
    ($(LREF RetireQueue)): P2's painter needed the same for textures and
    descriptor slots,)
$(LI and a join that waits for the point and then runs the releases, with
    device loss as a value ($(LREF RetireQueue.join)).)
)

A lost device reaches no point. Its releases are held until the device is
drained — `waitIdle` on a lost device returns once nothing runs (at once on a
real loss, where the kernel has stopped the context; after the work still
running under an injected one) — and only then run
($(LREF RetireQueue.releaseAfterDrain)). Freeing them earlier would free
memory a still-running submission reads.

Everything here is `nothrow @nogc`.
*/
module nga.retire;

import nga.api;
import nga.vulkan.backend : queryTimeline, waitTimeline;

@system nothrow @nogc:

/// A release: `run(payload)`, once its point is reached.
alias Release = void function(void* payload) nothrow @nogc;

/**
Releases keyed by timeline points. Fixed capacity: `retire` reports `false`
when full, and the caller joins (or collects) and retries.

What the order of releases is: a collection asks each timeline once and runs,
in the order they were retired, every release whose point that answer
reached. Releases on one
timeline therefore run in the order of their points (a timeline only grows,
and points retired on it do not decrease). Across timelines no order is
observable: two semaphores that both pass their points between two
collections cannot say which passed first, so their releases run in the order
retired, not the order reached.

`query` and `wait` are the backend's `queryTimeline` and `waitTimeline`; a
check substitutes its own to make a query fail on demand.
*/
struct RetireQueue(size_t capacity = 256, alias query = queryTimeline, alias wait = waitTimeline)
{
    private struct Entry
    {
        TimelinePoint point;
        Release release;
        void* payload;
    }

    private Entry[capacity] entries;
    private size_t first, count;
    private bool held; // the device was lost: nothing runs until it is destroyed
    ulong released; /// releases run so far

    @disable this(this);

    /// Releases waiting for their point.
    size_t pending() const => count;

    /// Runs `release(payload)` once `at` is reached. `false` when full.
    bool retire(TimelinePoint at, Release release, void* payload)
    {
        if (count == capacity)
            return false;
        entries[(first + count) % capacity] = Entry(at, release, payload);
        ++count;
        return true;
    }

    /**
    Runs every release whose point is reached, asking each timeline once per
    collection, without waiting: one value per timeline for the whole
    collection, so no release on a timeline runs while an earlier one on it,
    retired at a lower point, stays. `deviceLost` holds them all (see the
    module's note). Any other failed query ends the collection there: the
    releases already run are gone from the queue, the rest stay.
    */
    GpuError collect()
    {
        if (held)
            return GpuError.deviceLost;
        // The timelines asked so far and what each answered: at most one per
        // entry, so `capacity` bounds them.
        TimelineSemaphore*[capacity] asked = void;
        ulong[capacity] answers = void;
        size_t distinct;
        size_t kept;
        foreach (i; 0 .. count)
        {
            auto e = &entries[(first + i) % capacity];
            size_t t;
            while (t < distinct && asked[t] !is e.point.semaphore)
                ++t;
            if (t == distinct)
            {
                const error = query(e.point.semaphore, answers[t]);
                if (error != GpuError.none)
                {
                    // Whatever the error, the entries before `i` that ran
                    // must leave the queue, or a later collection (or
                    // `releaseAfterDrain`) would run them again.
                    if (error == GpuError.deviceLost)
                        held = true;
                    compact(i, kept);
                    return error;
                }
                asked[t] = e.point.semaphore;
                ++distinct;
            }
            if (e.point.value <= answers[t])
            {
                e.release(e.payload);
                ++released;
            }
            else
                entries[(first + kept++) % capacity] = *e;
        }
        count = kept;
        return GpuError.none;
    }

    /**
    The join: waits (at most `timeoutNs`) until `at` is reached, then runs
    every release that point covers. `none` means the memory those releases
    free is no longer read by the GPU; `deviceLost` means it is held until
    the device is destroyed; `timeout` means nothing was freed that was not
    already done.
    */
    GpuError join(TimelinePoint at, ulong timeoutNs = ulong.max)
    {
        if (held)
            return GpuError.deviceLost;
        const error = wait(at, timeoutNs);
        if (error == GpuError.deviceLost)
            held = true;
        if (error != GpuError.none)
            return error;
        return collect();
    }

    /// After `waitIdle` (or `destroyDevice`) on a lost device: runs every
    /// held release.
    void releaseAfterDrain()
    {
        foreach (i; 0 .. count)
        {
            auto e = &entries[(first + i) % capacity];
            e.release(e.payload);
            ++released;
        }
        first = count = 0;
        held = false;
    }

    // Keeps entries [from, count) after `kept` survivors of [0, from).
    private void compact(size_t from, size_t kept)
    {
        foreach (i; from .. count)
            entries[(first + kept++) % capacity] = entries[(first + i) % capacity];
        count = kept;
    }
}
