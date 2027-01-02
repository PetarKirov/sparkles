/**
Oracle 27: which points a submission may signal and wait for
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing); RHQ3).

A model counts the errors of a submission by its points, from the text and with
all that the library cannot know at once: where each counter stands and which
submissions are complete. Every script below runs against the library too, its
submissions taken before the driver.
*/
module sparkles.rhi.vulkan.timelines_test;

version (unittest):

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, hnsecs, msecs;
import std.algorithm.comparison : max, min;
import std.algorithm.iteration : map;
import std.algorithm.searching : all, any;
import std.array : array;
import std.conv : text;

import sparkles.rhi;
import sparkles.rhi.hazard_test : Point;
import sparkles.rhi.vulkan.fixture_test : Fixture, Gpu, open;
import sparkles.rhi.vulkan.hooks : Event, TestHooks;
import sparkles.rhi.vulkan.queue_test : injectLoss, Work;
import sparkles.rhi.vulkan.state : st;
import sparkles.vulkan.vulkan_c;

private:

// ---------------------------------------------------------------------------
// The model

/// What the contract says of a program's timelines.
struct Lines
{
@safe pure nothrow:
    /// A timeline.
    static struct Line
    {
        uint queue;
        ulong current; /// What its counter shows.
        ulong accepted; /// The greatest value signalled, or the initial one.
        ulong since = ulong.max; /// The lowest waited for since the host last saw all that waited complete.
    }

    /// An accepted submission.
    static struct Job
    {
        Point completion;
        const(Point)[] waits;
        bool seen; /// Whether the host observed it complete.
    }

    Line[] lines;
    Job[] jobs;
    ulong step = ulong.max;

    private bool complete(ref const Job job) const => lines[job.completion.timeline].current >= job.completion.value;

    /// Whether two values of a timeline lie too far apart.
    private bool far(ulong a, ulong b) const @nogc => max(a, b) - min(a, b) > step;

    /// How many points of a submission to `queue` break RHQ3, each counted once.
    size_t errors(uint queue, Point completion, const(Point)[] waits) const
    {
        const own = waits ~ completion;
        bool strays(size_t which)
        {
            const point = own[which];
            bool apart = far(point.value, lines[point.timeline].current);
            foreach (i, ref other; own)
                apart |= i != which && other.timeline == point.timeline && far(point.value, other.value);
            foreach (ref job; jobs)
                if (!complete(job))
                    foreach (ref other; job.waits ~ job.completion)
                        apart |= other.timeline == point.timeline && far(point.value, other.value);
            return apart;
        }

        const line = lines[completion.timeline];
        size_t count = line.queue != queue || completion.value <= line.accepted
            || completion.value > (1UL << 63) - 1 || strays(waits.length);
        foreach (i, ref wait; waits)
            count += wait.value > max(lines[wait.timeline].accepted, lines[wait.timeline].current) || strays(i);
        return count;
    }

    /// Whether a backend may refuse it all the same, which is no error (RHI-D202).
    bool mayRefuse(Point completion) const
    {
        const since = lines[completion.timeline].since;
        return completion.value > since && completion.value - since > step / 2;
    }

    /// It was accepted.
    void accept(Point completion, const(Point)[] waits)
    {
        jobs ~= Job(completion, waits);
        lines[completion.timeline].accepted = completion.value;
        foreach (ref wait; waits)
            lines[wait.timeline].since = min(lines[wait.timeline].since, wait.value);
    }

    /// The host reads a timeline's counter.
    void observe(uint timeline)
    {
        foreach (ref job; jobs)
            job.seen |= job.completion.timeline == timeline && complete(job);
        foreach (uint i, ref line; lines)
        {
            bool waited;
            foreach (ref job; jobs)
                if (!job.seen)
                    foreach (ref wait; job.waits)
                        waited |= wait.timeline == i;
            if (!waited)
                line.since = ulong.max;
        }
    }
}

// ---------------------------------------------------------------------------
// With the library

/// What becomes of a submission.
enum Answer { accepted, refused, either }

/// A program, in the model and on a device whose submissions are taken.
struct Script
{
    TestHooks* hooks;
    Fixture f;
    Lines model;
    Timeline*[] timelines;

    @disable this(this);

    static Script make(ulong step = 0)
    {
        auto hooks = new TestHooks;
        hooks.events = new Event[4096];
        hooks.captureSubmits = true;
        hooks.pretendQueues = [0, 2, 0];
        auto s = Script(hooks, open(Gpu.lavapipe, hooks, DeviceDesc(computeQueues: 2)));
        if (step)
            st(s.f.device).caps.maxTimelineStep = s.model.step = step;
        return s;
    }

    ~this()
    {
        if (f.device is null)
            return;
        foreach (i, ref line; model.lines)
            if (model.jobs.any!(job => job.completion.timeline == i))
                hooks.reach(timelines[i], line.accepted);
        cast(void) waitIdle(f.device);
        foreach (timeline; timelines)
            destroyTimeline(timeline);
    }

    uint timeline(ulong initial = 0, uint queue = 0)
    {
        timelines ~= createTimeline(f.device, queue, initial);
        assert(timelines[$ - 1] !is null);
        model.lines ~= Lines.Line(queue, initial, initial);
        return cast(uint) timelines.length - 1;
    }

    /// Submits to the queue of the completion's timeline, which must be answered so
    /// and have as many errors. Says whether it was accepted.
    bool submit(Point completion, const(Point)[] waits, Answer expected = Answer.accepted, size_t errors = 0,
        size_t line = __LINE__)
    {
        const queue = model.lines[completion.timeline].queue, at = text("line ", line);
        assert(model.errors(queue, completion, waits) == errors, at);
        assert((errors != 0) == (expected == Answer.refused), at);
        const taken = give(queue, completion, waits, at);
        assert(taken || expected != Answer.accepted, text(at, ": ", f.sink.last));
        assert(!taken || expected != Answer.refused, at);
        return taken;
    }

    /// ditto: to `queue`, as the library has it
    private bool give(uint queue, Point completion, const(Point)[] waits, string at)
    {
        import sparkles.rhi : submit;

        static TimelinePoint point(ref Script s, Point p) => TimelinePoint(s.timelines[p.timeline], p.value);
        auto points = new TimelinePoint[waits.length];
        foreach (i, wait; waits)
            points[i] = point(this, wait);
        SubmitDesc desc = { waits: points, completion: point(this, completion) };
        hooks.submitCount = 0;
        const reports = f.sink.count;
        const error = submit(f.device, desc, queue);
        assert(error == GpuError.none || error == GpuError.invalidArgument, at);
        const taken = error == GpuError.none;
        assert(hooks.submitCount == taken && f.sink.count == reports + !taken, at);
        if (taken)
            model.accept(completion, waits);
        return taken;
    }

    /// Its counter goes on, as far as its submissions signal.
    void reach(uint timeline, ulong value)
    {
        hooks.reach(timelines[timeline], value);
        model.lines[timeline].current = value;
    }

    /// The host looks.
    void observe(uint timeline)
    {
        ulong value;
        assert(queryTimeline(timelines[timeline], value) == GpuError.none
            && value == model.lines[timeline].current);
        model.observe(timeline);
    }
}

/// The largest value: signalled by what comes from below, and passed by nothing
/// (RHI-D264).
@("rhi.vulkan.timelines.largest")
@system unittest
{
    enum M = maxTimelineValue;
    auto s = Script.make;
    const below = s.timeline(M - 1), at = s.timeline(M);
    with (Answer)
    {
        s.submit(Point(below, M + 1), null, refused, 1);
        s.submit(Point(below, M), null);
        s.submit(Point(below, M + 1), null, refused, 1);
        assert(waitTimeline(TimelinePoint(s.timelines[below], M), Duration.zero) == GpuError.timeout);
        s.reach(below, M);
        assert(waitTimeline(TimelinePoint(s.timelines[below], M), Duration.zero) == GpuError.none);
        s.submit(Point(below, M + 1), null, refused, 1);
        s.submit(Point(at, M + 1), null, refused, 1);
    }
    const before = s.f.sink.count;
    assert(createTimeline(s.f.device, 0, M + 1) is null && s.f.sink.said("(invalidArgument)"));
    assert(s.f.sink.count == before + 1);
}

/// Values that nobody signals are waited for like others, up to the greatest that
/// somebody does (RHI-D268).
@("rhi.vulkan.timelines.nobodySignals")
@system unittest
{
    auto s = Script.make;
    const t = s.timeline, a = s.timeline(0, 1), b = s.timeline(0, 2);
    s.submit(Point(t, 2), null);
    s.submit(Point(a, 1), [Point(t, 1)]);
    s.submit(Point(a, 2), [Point(t, 2)]);
    s.submit(Point(b, 1), [Point(t, 3)], Answer.refused, 1);
    assert(waitTimeline(TimelinePoint(s.timelines[t], 1), Duration.zero) == GpuError.timeout);
    s.reach(t, 2);
    assert(waitTimeline(TimelinePoint(s.timelines[t], 1)) == GpuError.none);
}

/// The distances, by points, with the step lowered to what a driver may have
/// (RHI-D111, RHI-D202, RHI-D268, RHI-D271). Each case is a run of its own.
@("rhi.vulkan.timelines.distances")
@system unittest
{
    enum ulong L = int.max;
    with (Answer)
    {
        // From the current value, and from one still pending.
        foreach (held; [false, true])
        {
            auto s = Script.make(L);
            const t = s.timeline, a = s.timeline(0, 1);
            s.submit(Point(t, L + 1), null, refused, 1);
            s.submit(Point(t, 1), null);
            s.reach(t, 1);
            s.submit(Point(t, L + 1), null);
            if (!held)
                s.reach(t, L + 1);
            s.submit(Point(a, 1), [Point(t, 0)], refused, 1);
            s.submit(Point(a, 1), [Point(t, 1)]);
        }
        // From a wait that was satisfied before it was made, until the host has seen
        // its submission complete.
        foreach (state; 0 .. 3)
        {
            auto s = Script.make(L);
            const t = s.timeline(2), a = s.timeline(0, 1);
            s.submit(Point(a, 1), [Point(t, 1)]);
            if (state >= 1)
                s.reach(a, 1);
            if (state == 2)
                s.observe(a);
            assert(s.model.mayRefuse(Point(t, L + 2)) == (state < 2));
            s.submit(Point(t, L + 2), null, state == 0 ? refused : state == 1 ? either : accepted, state == 0);
        }
        // One complete and not seen to be, and one held back. Half a step past the
        // first is nobody's to refuse.
        foreach (far; [false, true])
        {
            auto s = Script.make(L);
            const t = s.timeline(2), a = s.timeline(0, 1), b = s.timeline(0, 2);
            s.submit(Point(a, 1), [Point(t, 1)]);
            s.submit(Point(b, 1), [Point(t, 2)]);
            s.reach(a, 1);
            assert(!s.model.mayRefuse(Point(t, 1 + L / 2)) && s.model.mayRefuse(Point(t, 2 + L / 2)));
            if (!far)
            {
                s.submit(Point(t, 1 + (1UL << 30) - 1), null);
                continue;
            }
            if (s.submit(Point(t, L + 2), null, either))
                continue;
            s.reach(b, 1);
            s.observe(a);
            s.observe(b);
            s.submit(Point(t, L + 2), null);
        }
        // Two points of one submission, each of which is then an error; the last is
        // what the program may put in the place of a retirement long past (RAL10).
        foreach (each; [Point(1, L + 2), Point(1, L + 1), Point(2, L + 2)])
        {
            const wait = each.timeline, signal = each.value, apart = signal - wait > L;
            auto s = Script.make(L);
            const t = s.timeline(2);
            s.submit(Point(t, signal), [Point(t, wait)], apart ? refused : accepted, apart ? 2 : 0);
        }
        // Every wait that strays is counted, and the one that does not is none.
        auto s = Script.make(L);
        const t = s.timeline(L + 3), a = s.timeline(0, 1);
        s.submit(Point(a, 1), [Point(t, 1), Point(t, 2), Point(t, 3)], refused, 2);
    }
}

/// Random programs, each submission of which is answered as the model says: what
/// has an error is refused, and what has none is accepted but where RHI-D202
/// lets it be refused.
@("rhi.vulkan.timelines.random")
@system unittest
{
    import std.random : choice, Random, uniform;

    enum ulong step = 100;
    uint[4] errorsOf; // how many submissions had so many
    uint early;
    foreach (seed; 0 .. 16)
    {
        auto random = Random(seed);
        auto s = Script.make(step);
        foreach (uint i; 0 .. 6)
            s.timeline(uniform(0, 2, random) * 40, i % 3);
        foreach (round; 0 .. 800)
        {
            const t = uniform(0u, 6u, random);
            auto line = &s.model.lines[t];
            final switch (uniform(0, 5, random))
            {
            case 0, 1, 2:
                auto waits = new Point[uniform(0, 4, random)];
                foreach (ref wait; waits)
                {
                    const of = uniform(0u, 6u, random);
                    const top = s.model.lines[of].accepted + 1;
                    wait = Point(of, top - min(top, uniform(0UL, 130, random)));
                }
                const point = Point(t, line.accepted + uniform(uniform(0, 8, random) ? 1 : 0, 90, random));
                const queue = uniform(0, 12, random) ? line.queue : (line.queue + 1) % 3;
                const errors = s.model.errors(queue, point, waits), may = s.model.mayRefuse(point);
                const where = text("seed ", seed, ", round ", round, ": ", point, " ", waits);
                const taken = s.give(queue, point, waits, where);
                assert(!taken || errors == 0, where);
                assert(taken || errors != 0 || may, text(where, ": ", s.f.sink.last));
                ++errorsOf[min(errors, 3)];
                early += !taken && errors == 0;
                break;
            case 3:
                // The queue goes on to its next point, in the order it was given them.
                foreach (ref job; s.model.jobs)
                {
                    const p = job.completion;
                    if (s.model.lines[p.timeline].queue != line.queue || s.model.complete(job))
                        continue;
                    if (job.waits.all!(wait => s.model.lines[wait.timeline].current >= wait.value))
                        s.reach(p.timeline, p.value);
                    break;
                }
                break;
            case 4:
                s.observe(t);
                break;
            }
        }
    }
    assert(errorsOf[].all!(n => n > 50) && early > 0, text(errorsOf, " ", early));
}

/// A wait for what nobody has signalled, on a clock that the test moves: a poll
/// returns at once, a tick less than for ever takes all of it, and for ever lasts
/// until a submission signals it or the device is lost. What no submission can
/// signal ends by the last alone (RHQ4, RHQ5).
@("rhi.vulkan.timelines.waits")
@system unittest
{
    enum largest = Duration.max - 1.hnsecs, slice = 20_000_000;
    auto w = Work.make();
    with (w)
    {
        size_t waits()
        {
            size_t n;
            foreach (ref event; hooks.log)
                if (event.name == "WaitSemaphores")
                {
                    assert(event.nativeTimeout <= slice, "no longer than a piece");
                    ++n;
                }
            return n;
        }

        foreach (value; [1, maxTimelineValue + 1])
        {
            foreach (timeout; [-1.hnsecs, Duration.min, Duration.zero])
            {
                hooks.clearLog();
                assert(waitTimeline(at(value), timeout) == GpuError.timeout && waits == 1);
            }
            // Each native wait takes a quarter of it, so the fifth is its last.
            hooks.clearLog();
            hooks.passed = Duration.zero;
            hooks.waitTakes = largest / 4;
            hooks.inject("WaitSemaphores", VK_TIMEOUT, 5);
            assert(waitTimeline(at(value), largest) == GpuError.timeout);
            assert(waits == 5 && hooks.spent, "all of it, and no more");
            hooks.waitTakes = hooks.passed = Duration.zero;
        }

        // Without limit, past what any other timeout has.
        shared GpuError[2] got = GpuError.timeout;
        hooks.clearLog();
        auto signalled = new Thread({ atomicStore(got[0], waitTimeline(at(1))); }).start();
        auto never = new Thread({ atomicStore(got[1], waitTimeline(at(maxTimelineValue + 1))); }).start();
        while (waits < 6)
            Thread.sleep(1.msecs);
        assert(atomicLoad(got[0]) == GpuError.timeout);
        assert(copy() == GpuError.none);
        signalled.join();
        assert(atomicLoad(got[0]) == GpuError.none);
        const before = waits;
        while (waits < before + 3)
            Thread.sleep(1.msecs);
        assert(atomicLoad(got[1]) == GpuError.timeout, "no submission signals it");
        injectLoss(device);
        never.join();
        assert(atomicLoad(got[1]) == GpuError.deviceLost);
        destroyAll();
        cast(void) waitIdle(device);
    }
}
