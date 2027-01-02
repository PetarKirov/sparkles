/**
Scripts for the retire queue on timelines advanced by hand
($(LINK2 ../../../../docs/specs/rhi/testing.md, testing), oracle 14).
*/
module sparkles.rhi.retire_test;

version (unittest):

import core.time : Duration;

import sparkles.rhi.retire : Release, RetireQueueT;
import sparkles.rhi.types : DeviceStatus, GpuError, Timeline, TimelinePoint;

private:

/// Two timelines, each a value and the error its next query gives.
struct Hand
{
    ulong[2] value;
    GpuError[2] failure;
    uint[2] queries;
    DeviceStatus device;
    GpuError waitResult;

    Timeline* timeline(size_t i) return @trusted => cast(Timeline*) &value[i];

    TimelinePoint at(size_t i, ulong v) return => TimelinePoint(timeline(i), v);
}

struct HandClock
{
    Hand* hand;

nothrow @nogc:
    private size_t indexOf(Timeline* t) const => cast(ulong*) t - hand.value.ptr;

    GpuError query(Timeline* t, out ulong value)
    {
        const i = indexOf(t);
        ++hand.queries[i];
        if (hand.failure[i] == GpuError.deviceLost)
            hand.device.lost = true;
        value = hand.value[i];
        return hand.failure[i];
    }

    GpuError wait(TimelinePoint p, Duration)
    {
        if (hand.waitResult != GpuError.none)
            return hand.waitResult;
        const i = indexOf(p.timeline);
        if (hand.value[i] < p.value)
            hand.value[i] = p.value;
        return GpuError.none;
    }

    DeviceStatus status() const => hand.device;
}

alias Queue = RetireQueueT!HandClock;

/// What ran, in order: a letter per completion, its capital per abandonment.
struct Log
{
    char[32] text;
    size_t length;
    Queue* queue; /// For a release that calls it.
    bool refused = true;

    const(char)[] take() return
    {
        const n = length;
        length = 0;
        return text[0 .. n];
    }
}

struct Note
{
    Log* log;
    char letter;
}

void completed(void* p) nothrow @nogc
{
    auto note = cast(Note*) p;
    note.log.text[note.log.length++] = note.letter;
}

void abandoned(void* p) nothrow @nogc
{
    auto note = cast(Note*) p;
    note.log.text[note.log.length++] = cast(char)(note.letter - 32);
}

Release note(ref Note n) => Release(&completed, &abandoned, &n);

/// A hand, a queue over it and lettered releases that write to a log.
struct Script
{
    Hand hand;
    Queue queue;
    Log log;
    Note[8] notes;

    void start(size_t capacity = 8)
    {
        queue.clock.hand = &hand;
        assert(queue.reserve(capacity));
        foreach (i, ref n; notes)
            n = Note(&log, cast(char)('a' + i));
    }

    Release opIndex(char c) => note(notes[c - 'a']);
}

/// Releases run at their points and no earlier, in the order retired.
@("rhi.retire.collect.runsAtItsPoint")
@system unittest
{
    Script s;
    s.start();
    with (s)
    {
        assert(queue.retire(hand.at(0, 1), s['a']));
        assert(queue.retire(hand.at(1, 1), s['b']));
        assert(queue.retire(hand.at(0, 2), s['c'], s['d']));
        assert(queue.collect() == GpuError.none && log.take == "" && queue.length == 4);
        assert(hand.queries == [1, 1], "one query of each timeline a collection");
        hand.value[1] = 5;
        assert(queue.collect() == GpuError.none && log.take == "b");
        hand.value[0] = 2;
        assert(queue.collect() == GpuError.none && log.take == "acd" && queue.length == 0);
        assert(queue.collect() == GpuError.none && log.take == "", "each ran once");
    }
}

/// Across two timelines the order is that of retirement.
@("rhi.retire.collect.orderAcrossTimelines")
@system unittest
{
    Script s;
    s.start();
    with (s)
    {
        queue.retire(hand.at(1, 9), s['a']);
        queue.retire(hand.at(0, 1), s['b']);
        queue.retire(hand.at(1, 3), s['c']);
        hand.value = [1, 9];
        assert(queue.collect() == GpuError.none && log.take == "abc");
    }
}

/// A call that does not fit queues nothing (RHM10's queue half).
@("rhi.retire.retire.allOrNone")
@system unittest
{
    Script s;
    s.start(3);
    with (s)
    {
        assert(queue.retire(hand.at(0, 1), s['a']));
        assert(!queue.retire(hand.at(0, 1), s['b'], s['c'], s['d']) && queue.length == 1);
        assert(!queue.retire(hand.at(0, 1), s['b'], Release.init) && queue.length == 1, "no completion");
        assert(queue.retire(hand.at(0, 1), s['b'], s['c']) && queue.length == 3);
        assert(!queue.reserve(2) && queue.reserve(4) && queue.retire(hand.at(0, 1), s['d']));
        hand.value[0] = 1;
        assert(queue.collect() == GpuError.none && log.take == "abcd");
    }
}

/// A failed query leaves no release that ran, and keeps the others.
@("rhi.retire.collect.failedQuery")
@system unittest
{
    static foreach (failure; [GpuError.outOfMemory, GpuError.deviceLost])
    {{
        Script s;
        s.start();
        with (s)
        {
            queue.retire(hand.at(0, 1), s['a']);
            queue.retire(hand.at(1, 1), s['b']);
            queue.retire(hand.at(0, 1), s['c']);
            hand.value = [1, 1];
            hand.failure[1] = failure;
            assert(queue.collect() == failure);
            assert(log.take == "a" && queue.length == 2, "`c` had not been found due");
            hand.failure[1] = GpuError.none;
            if (failure == GpuError.deviceLost)
            {
                assert(queue.collect() == GpuError.deviceLost && log.take == "");
                assert(queue.join(hand.at(0, 1)) == GpuError.deviceLost && log.take == "");
                queue.releaseAfterDrain();
                assert(log.take == "" && queue.length == 2, "no drain yet");
                hand.device.drained = true;
                queue.releaseAfterDrain();
                assert(log.take == "bc");
                queue.releaseAfterDrain();
                assert(log.take == "", "a later call finds nothing");
            }
            else
                assert(queue.collect() == GpuError.none && log.take == "bc");
        }
    }}
}

/// Under quarantine each release is abandoned once, in order, and none
/// completes; an empty abandonment counts as run (RHQ15).
@("rhi.retire.releaseAfterDrain.quarantine")
@system unittest
{
    Script s;
    s.start();
    with (s)
    {
        queue.retire(hand.at(0, 1), s['a'], Release(&completed, null, &notes[1]), s['c']);
        hand.device = DeviceStatus(lost: true, quarantined: true);
        queue.releaseAfterDrain();
        assert(log.take == "AC" && queue.length == 0);
        queue.releaseAfterDrain();
        assert(log.take == "");
    }
}

/// After an observed loss a release stays the caller's, whatever became of the
/// device, and what was held before is kept for the drain (RHQ10, RHQ12).
@("rhi.retire.afterLoss")
@system unittest
{
    Script s;
    s.start();
    with (s)
    {
        assert(queue.retire(hand.at(0, 1), s['a']));
        foreach (status; [DeviceStatus(lost: true), DeviceStatus(lost: true, drained: true),
                DeviceStatus(lost: true, quarantined: true)])
        {
            hand.device = status;
            assert(!queue.retire(hand.at(0, 1), s['b']) && !queue.retire(hand.at(0, 1)) && queue.length == 1);
        }
        hand.device = DeviceStatus(lost: true, drained: true);
        queue.releaseAfterDrain();
        assert(log.take == "a" && queue.length == 0);
    }
}

/// On a live device there is nothing to release after.
@("rhi.retire.releaseAfterDrain.live")
@system unittest
{
    Script s;
    s.start();
    with (s)
    {
        queue.retire(hand.at(0, 1), s['a']);
        queue.releaseAfterDrain();
        assert(log.take == "" && queue.length == 1);
        // A join runs exactly what is due, and a wait that fails runs nothing.
        queue.retire(hand.at(0, 2), s['b']);
        hand.waitResult = GpuError.timeout;
        assert(queue.join(hand.at(0, 1)) == GpuError.timeout && log.take == "");
        hand.waitResult = GpuError.none;
        assert(queue.join(hand.at(0, 1)) == GpuError.none && log.take == "a");
        assert(queue.join(hand.at(0, 2)) == GpuError.none && log.take == "b");
    }
}

/// A release that calls its own queue is refused, and changes nothing.
@("rhi.retire.Release.mustNotCallItsQueue")
@system unittest
{
    static void nested(void* p) nothrow @nogc
    {
        auto log = cast(Log*) p;
        auto queue = log.queue;
        const before = queue.length;
        log.refused = queue.collect() == GpuError.invalidArgument
            && queue.join(TimelinePoint.init) == GpuError.invalidArgument
            && !queue.retire(TimelinePoint(cast(Timeline*) p, 1), Release(&completed))
            && !queue.reserve(100);
        queue.releaseAfterDrain();
        log.refused = log.refused && queue.length == before;
        log.text[log.length++] = 'n';
    }

    Script s;
    s.start();
    with (s)
    {
        log.queue = &queue;
        queue.retire(hand.at(0, 1), Release(&nested, null, &log));
        queue.retire(hand.at(0, 2), s['a']);
        hand.value[0] = 1;
        assert(queue.collect() == GpuError.none && log.take == "n" && log.refused);
        hand.value[0] = 2;
        assert(queue.collect() == GpuError.none && log.take == "a");
    }
}

/// Random scripts against a reference that keeps a plain list.
@("rhi.retire.model")
@system unittest
{
    import std.random : Mt19937, uniform;

    foreach (seed; 0 .. 200)
    {
        auto rng = Mt19937(seed);
        Script s;
        s.start();
        static struct Ref { size_t timeline; ulong point; char letter; }
        Ref[] expected;
        with (s) foreach (step; 0 .. 60)
        {
            final switch (uniform(0, 3, rng))
            {
            case 0:
                const t = uniform(0, 2, rng), p = hand.value[t] + uniform(0, 4, rng);
                const c = cast(char)('a' + uniform(0, 8, rng));
                assert(queue.retire(hand.at(t, p), s[c]) == (expected.length < 8));
                if (expected.length < 8)
                    expected ~= Ref(t, p, c);
                break;
            case 1:
                hand.value[uniform(0, 2, rng)] += uniform(0, 3, rng);
                break;
            case 2:
                string ran;
                Ref[] rest;
                foreach (r; expected)
                    if (hand.value[r.timeline] >= r.point)
                        ran ~= r.letter;
                    else
                        rest ~= r;
                expected = rest;
                assert(queue.collect() == GpuError.none && log.take == ran);
            }
        }
        s.hand.value = [1000, 1000];
        s.queue.collect();
    }
}
