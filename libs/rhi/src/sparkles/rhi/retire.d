/**
The retire queue: releases that run once the GPU is done
($(LINK2 ../../../../docs/specs/rhi/submission.md, submission), RHQ10 to RHQ12).

A program frees what a submission used by retiring a release at the
submission's completion point. A $(LREF RetireQueueT.collect) runs the releases
whose points the GPU has reached, and a $(LREF RetireQueueT.join) waits for a
point first. On a lost device both hold everything until `waitIdle` has
drained it and $(LREF RetireQueueT.releaseAfterDrain) is called.

A queue is used by one thread at a time. Each call that may run a release pins
its caller, so a wait inside one blocks the thread, and no other fiber of that
thread can enter the queue between two releases.
*/
module sparkles.rhi.retire;

import core.time : Duration;

import sparkles.rhi.host : makeArray, Pinned, unmakeArray;
import sparkles.rhi.types : DeviceStatus, GpuError, Timeline, TimelinePoint;

/**
What a program does once its point is reached. Exactly one of the two actions
runs, once. Neither may call the queue, suspend its fiber, or wait for another
fiber of its thread.
*/
struct Release
{
    /// Runs after an observation of the point, or after the drain.
    void function(void* context) nothrow @nogc complete;
    /// Runs instead when the device is quarantined (RHQ15). It may destroy
    /// host-side state, and must not reuse memory the GPU can reach. May be null.
    void function(void* context) nothrow @nogc abandon;
    /// Passed to either.
    void* context;
}

/**
Releases keyed by timeline point, over a `Clock` that says how far each
timeline has come:

$(UL
$(LI `GpuError query(Timeline*, out ulong value)`, without waiting;)
$(LI `GpuError wait(TimelinePoint, Duration)`;)
$(LI `DeviceStatus status()`.)
)

`sparkles.rhi.RetireQueue` is this over a device.
*/
struct RetireQueueT(Clock)
{
    private static struct Entry
    {
        TimelinePoint point;
        Release release;
    }

    private static struct Asked
    {
        Timeline* timeline;
        ulong value;
    }

    /// The clock.
    Clock clock;
    private Entry[] held; // in the order they were retired
    private size_t count;
    private Entry[] due; // scratch of a collection, as long as `held`
    private Asked[] asked; // ditto
    private bool running;

    @disable this(this);

    /**
    Makes room for `capacity` releases, keeping those held. `false`, with the
    queue unchanged, when the host is out of memory, when more are held, or
    from inside a release.
    */
    bool reserve(size_t capacity) @system nothrow @nogc
    {
        if (running || capacity < count)
            return false;
        bool a, b, c;
        auto newHeld = makeArray!Entry(capacity, a);
        auto newDue = makeArray!Entry(capacity, b);
        auto newAsked = makeArray!Asked(capacity, c);
        if (a && b && c)
        {
            newHeld[0 .. count] = held[0 .. count];
            unmakeArray(held);
            unmakeArray(due);
            unmakeArray(asked);
            held = newHeld;
            due = newDue;
            asked = newAsked;
            return true;
        }
        unmakeArray(newHeld);
        unmakeArray(newDue);
        unmakeArray(newAsked);
        return false;
    }

    /// Every release must have run.
    ~this() @system nothrow @nogc
    {
        assert(count == 0, "a retire queue was destroyed with releases in it");
        unmakeArray(held);
        unmakeArray(due);
        unmakeArray(asked);
    }

    /// How many releases wait.
    size_t length() const @safe pure nothrow @nogc => count;

    /// How many releases fit.
    size_t capacity() const @safe pure nothrow @nogc => held.length;

    /**
    Queues every one of `releases` at `point`, or none: `false` leaves them the
    caller's, when they do not fit, when one has no completion, from inside a
    release, or once a loss of the device has been observed. Retire what a
    `submit` names only once that call has returned.
    */
    bool retire(TimelinePoint point, scope const(Release)[] releases...) @system nothrow @nogc
    {
        if (running || point.timeline is null || releases.length > held.length - count || clock.status.lost)
            return false;
        foreach (ref release; releases)
            if (release.complete is null)
                return false;
        foreach (ref release; releases)
            held[count++] = Entry(point, cast(Release) release);
        return true;
    }

    /**
    Runs every release whose point is reached, in the order they were retired,
    asking each timeline once and never waiting. A failed query ends the
    search: what was found due by then runs, the rest stays, and the query's
    error is returned. On a device already known to be lost it runs nothing and
    returns `deviceLost`.
    */
    GpuError collect() @system nothrow @nogc
    {
        const pinned = Pinned.enter();
        if (running)
            return GpuError.invalidArgument;
        return collectPinned();
    }

    /**
    Waits at most `timeout` for `point`, then collects. `none` says the point is
    reached and every due release has run.
    */
    GpuError join(TimelinePoint point, Duration timeout = Duration.max) @system nothrow @nogc
    {
        const pinned = Pinned.enter();
        if (running)
            return GpuError.invalidArgument;
        if (clock.status.lost)
            return GpuError.deviceLost;
        const error = clock.wait(point, timeout);
        return error == GpuError.none ? collectPinned() : error;
    }

    /**
    After a loss: completes every held release if the device's drain is
    established, abandons each if the device is quarantined, and otherwise
    keeps them.
    */
    void releaseAfterDrain() @system nothrow @nogc
    {
        const pinned = Pinned.enter();
        const status = clock.status;
        if (running || !status.lost || (!status.drained && !status.quarantined))
            return;
        const taken = count;
        due[0 .. taken] = held[0 .. taken];
        count = 0;
        run(taken, abandon: status.quarantined);
    }

    private GpuError collectPinned() @system nothrow @nogc
    {
        if (clock.status.lost)
            return GpuError.deviceLost;
        size_t answers, taken, kept;
        GpuError error;
        foreach (i; 0 .. count)
        {
            const entry = &held[i];
            bool reached;
            if (error == GpuError.none)
            {
                size_t t;
                while (t < answers && asked[t].timeline !is entry.point.timeline)
                    ++t;
                if (t == answers)
                {
                    asked[t].timeline = cast(Timeline*) entry.point.timeline;
                    error = clock.query(asked[t].timeline, asked[t].value);
                    answers += error == GpuError.none;
                }
                reached = error == GpuError.none && asked[t].value >= entry.point.value;
            }
            // Everything due leaves the queue before any of it runs.
            if (reached)
                due[taken++] = held[i];
            else
                held[kept++] = held[i];
        }
        count = kept;
        run(taken, abandon: false);
        return error;
    }

    private void run(size_t taken, bool abandon) @system nothrow @nogc
    {
        running = true;
        foreach (ref entry; due[0 .. taken])
        {
            const action = abandon ? entry.release.abandon : entry.release.complete;
            if (action !is null)
                action(entry.release.context);
        }
        running = false;
    }
}
