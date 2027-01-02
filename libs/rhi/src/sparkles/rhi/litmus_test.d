/**
The counter bound's litmus test
($(LINK2 ../../../../docs/specs/rhi/testing.md, testing), oracle 23's F1): the
library's own `recordHanded` and `judge` on two real threads, in the shape of
`sparkles.base.sync`'s litmus tests.

A writer stands for submissions followed by the GPU's signal, a reader for
queries. Each round streams through many independent timelines, one signal
apiece, with the reader ahead of the writer. The reader judges every read, with
no branch between the counter's read and the bound's load, which would hide the
reordering under test.

A device is lost when the bound's load finishes before the counter's read has
begun, and the writer does both of its stores in between. Two loads of cached
words leave almost no such time. So the read's address comes out of a chain of
multiplications, as a driver's call takes its time before it reads, while
nothing holds the bound's load back but the fence. How long the chain must be
depends on the core, so the rounds take turns among several lengths.

On arm64, in an optimized build (`dub test :rhi -b bench -- -i litmus`), the
platform whose every ordering is weakened and the variant without the reader's
fence must lose a healthy device in each of several searches, and the native
platform must lose none in ten times the reads such a search takes; otherwise
its silence proves nothing. The variant without the writer's fence is only
counted, no Arm host having shown that gap. x86-64 is a control, and an
unoptimized build only runs the native variant's check.
*/
module sparkles.rhi.litmus_test;

version (unittest):

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, seconds;

import sparkles.base.sync.platform : NativePlatform, Order;
import sparkles.base.sync.weak_platform : WeakPlatform;
import sparkles.rhi.fence : FencedPlatform, nativeFence, WithFence;
import sparkles.rhi.observation : CounterT, LossMarkT, Reading;
import sparkles.test_runner.attributes : serial;

private:

enum size_t instances = 20_000;

version (D_Optimized)
    enum bool optimized = true;
else
    enum bool optimized = false;
version (AArch64)
    enum bool mustLose = optimized;
else
    enum bool mustLose = false;

/// How long a variant runs that must lose nothing or is only counted, and how
/// long one that must lose may search.
enum Duration counting = optimized ? 6.seconds : Duration.zero;
enum Duration searching = mustLose ? 60.seconds : Duration.zero; /// ditto
enum uint leastRounds = 10;
enum uint searches = mustLose ? 20 : 1; /// How often each of them must find a loss.

/// The multiplications before the counter's read, one length a round.
static immutable size_t[] chains = [0, 32, 64, 128];

/// What the optimizer may not know of: else it would drop the chain.
shared ulong factor = 0x9E37_79B9_7F4A_7C15, flip = 0x5555, none = 0;

void noFence(Order o)() @safe nothrow @nogc {}

template fenceExcept(Order dropped)
{
    void fenceExcept(Order o)() @safe nothrow @nogc
    {
        static if (o != dropped)
            nativeFence!o();
    }
}

struct Tally
{
    ulong losses, reads;
    uint rounds;
}

/// The driver's counter: plain accesses, whatever `P` is.
struct Gpu
{
    shared ulong value;
    void signal(ulong v) @safe nothrow @nogc => NativePlatform.store!(Order.relaxed)(value, v);
    ulong read() @safe nothrow @nogc => NativePlatform.load!(Order.relaxed)(value);
}

void round(P)(ref Tally total, size_t chain) @system
{
    auto counters = new CounterT!P[instances];
    auto losses = new LossMarkT!P[instances];
    auto gpus = new Gpu[instances];
    shared bool go;
    ulong lost, reads;
    auto reader = new Thread({
        const a = atomicLoad(factor), b = atomicLoad(flip), zero = atomicLoad(none);
        atomicStore(go, true);
        size_t k;
        while (k < instances)
        {
            ulong slow = k;
            foreach (_; 0 .. chain)
                slow = (slow ^ b) * a;
            const value = gpus[k + cast(size_t)(slow & zero)].read();
            lost += counters[k].judge(value, losses[k]) == Reading.lost;
            ++reads;
            k += value != 0;
        }
    }).start();
    while (!atomicLoad(go)) {}
    foreach (k; 0 .. instances)
    {
        counters[k].recordHanded(1);
        gpus[k].signal(1);
    }
    reader.join();
    total.losses += lost;
    total.reads += reads;
    ++total.rounds;
}

Tally run(P)(Duration time, bool untilLoss) @system
{
    Tally total;
    const start = MonoTime.currTime;
    do
        round!P(total, chains[total.rounds % $]);
    while (!(untilLoss && total.losses > 0)
        && (total.rounds < leastRounds || MonoTime.currTime - start < time));
    return total;
}

/// Searches with `P` until each found a loss or ran out of its time. `missed`
/// counts those that found none.
Tally search(P)(out uint missed) @system
{
    Tally all;
    foreach (_; 0 .. searches)
    {
        const t = run!P(searching / searches, true);
        all.losses += t.losses;
        all.reads += t.reads;
        all.rounds += t.rounds;
        missed += t.losses == 0;
    }
    return all;
}

/// The library's own run, made once for both tests.
Tally native() @system
{
    __gshared Tally t; // the tests are serial
    if (t.rounds == 0)
    {
        t = run!FencedPlatform(counting, false);
        report("both fences", t);
    }
    return t;
}

void report(string variant, Tally t) @system
{
    import std.stdio : writefln;

    writefln("counter bound, %s: %d healthy devices lost in %d reads, %d rounds", variant, t.losses, t.reads,
        t.rounds);
}

/// The library loses no healthy device.
@serial @("rhi.litmus.bound.native")
@system unittest
{
    assert(native.losses == 0, "a healthy device was marked lost (RHB18)");
}

/// The weakened platform and the reader without its fence do, on arm64.
@serial @("rhi.litmus.bound.mutants")
@system unittest
{
    uint weakMissed, readerMissed;
    const weak = search!(WithFence!(WeakPlatform, noFence))(weakMissed);
    report("every ordering weakened", weak);
    const reader = search!(WithFence!(NativePlatform, fenceExcept!(Order.acquire)))(readerMissed);
    report("no reader's fence", reader);
    const writer = run!(WithFence!(NativePlatform, fenceExcept!(Order.seqCst)))(counting, false);
    report("no writer's fence", writer);
    static if (mustLose)
    {
        assert(weakMissed == 0 && readerMissed == 0,
            "a search with a mutant lost no device, so the native run proves nothing");
        assert(native.reads >= 10 * (reader.reads / searches), "the native run is too short to prove anything");
    }
}
