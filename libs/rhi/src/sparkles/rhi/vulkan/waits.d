/**
Which values of a timeline a submission may still be waiting for
($(LINK2 ../../../../../docs/specs/rhi/submission.md, submission), RHQ3).

Vulkan bounds how far a new signal may be from every pending wait, not from the
counter alone, so the lowest value waited for has to be known. Remembering each
wait would take memory without a limit. Instead the waits are kept in two
groups, each with its lowest value and, by queue, its last submission. A
queue's submissions complete in order, so once those have completed the whole
group has; the newer group then takes the older one's place.

The lowest value is thus never too high, and nothing past Vulkan's limit is
accepted. It can be too low, by as much as the host has not looked: whether a
group has completed is asked of the driver only when a signal would go more than
half the limit past the lowest value. A group can by then hold every wait since
the one before it, so a valid signal is refused if it goes past the limit from
any wait made since the host last saw all the waiting submissions complete. A
program that never asks for a timeline others wait with can so lose up to half
the limit, which is about 2^30 where the limit is the least Vulkan allows.
*/
module sparkles.rhi.vulkan.waits;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.types : DeviceCaps;
import sparkles.rhi.vulkan.state : TimelineState;

package(sparkles.rhi) @system nothrow @nogc:

/// The waits for one timeline that may still be pending. All but `lowest` is
/// guarded by the device's registry lock.
struct PendingWaits
{
    /// A submission, by what it signals.
    private static struct Waiter
    {
        TimelineState* completion;
        ulong value;

        /// Whether the host knows that it has completed.
        package(sparkles.rhi) bool done() nothrow @nogc => completion.counter.hasReached(value);
    }

    /// The last waiting submission of a queue and the one it replaced, each with
    /// the lowest value the queue's submissions up to it wait for.
    private static struct Last
    {
        Waiter now;
        Waiter before;
        ulong lowest = ulong.max;
        ulong lowestBefore = ulong.max;
    }

    private static struct Group
    {
        Last[DeviceCaps.maxQueues] last;

        ulong lowest() nothrow @nogc
        {
            ulong least = ulong.max;
            foreach (ref l; last)
                if (l.lowest < least)
                    least = l.lowest;
            return least;
        }
    }

    private Group older;
    private Group newer;
    private shared ulong lowestWord = ulong.max;

nothrow @nogc:
    /// The least value that may still be waited for; `ulong.max` for none.
    ulong lowest() => NativePlatform.load!(Order.seqCst)(lowestWord);

    /// A submission to `queue`, which signals `value` of `completion`, is about
    /// to wait for `waited`.
    void add(uint queue, TimelineState* completion, ulong value, ulong waited)
    {
        settle((ref w) => w.done);
        const waiter = Waiter(completion, value);
        auto last = &newer.last[queue];
        if (last.now != waiter)
            *last = Last(cast(Waiter) waiter, last.now, last.lowest, last.lowest);
        if (waited < last.lowest)
            last.lowest = waited;
        publish();
    }

    /// That submission was refused, so it waits for nothing.
    void remove(uint queue, TimelineState* completion, ulong value)
    {
        foreach (group; [&older, &newer].staticArray)
            if (group.last[queue].now == Waiter(completion, value))
            {
                const was = group.last[queue].lowestBefore;
                group.last[queue] = Last(group.last[queue].before, Waiter.init, was, was);
            }
        publish();
    }

    /// Lets go of the groups whose submissions `reached` says have completed.
    void settle(scope bool delegate(ref Waiter) nothrow @nogc reached)
    {
        bool completed(ref Group group)
        {
            foreach (ref last; group.last)
                if (last.now.completion !is null && !reached(last.now))
                    return false;
            return true;
        }

        foreach (_; 0 .. 2)
        {
            if (!completed(older))
                break;
            older = newer;
            newer = Group.init;
        }
        publish();
    }

    /// `completion` is being destroyed, so all it signals has been reached.
    void forget(TimelineState* completion)
    {
        foreach (group; [&older, &newer].staticArray)
            foreach (ref last; group.last)
            {
                if (last.before.completion is completion)
                    last.before = Waiter.init;
                if (last.now.completion is completion)
                    last.now = Waiter.init;
            }
    }

    private void publish()
    {
        const a = older.lowest, b = newer.lowest;
        const value = a < b ? a : b;
        NativePlatform.store!(Order.seqCst)(lowestWord, value);
    }
}

private T[n] staticArray(T, size_t n)(T[n] items) => items;
