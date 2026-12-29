/**
RHB18's bound on a timeline's counter, written over a fenced platform policy
(`counter_bound.platform`).

The backend records the greatest value it has handed to the driver before
the native submit; a reader reads the counter, then loads the bound, and a
counter above the bound marks the device lost. The bound's store and load
are sequentially consistent, as RHB18 words them, and RHI-D87 adds a fence on
each side:

$(UL
$(LI the writer: record the bound, then a sequentially consistent fence, then
    the submit, so the driver's signal cannot become visible before the
    bound;)
$(LI the reader: read the counter, then an acquire fence, then load the
    bound, so the bound's load cannot be satisfied before the counter's read.
    A sequentially consistent load does not order a plain load before it:
    on Arm, `ldr; ldar` may perform the `ldar` first.))

`Counter` models the driver's side: its signal is a relaxed store (the GPU's
write) and its read a relaxed load (`vkGetSemaphoreCounterValue`, which
promises no ordering). It is a CPU model of a driver, not a driver.
*/
module counter_bound.bound;

import sparkles.base.sync.platform : Order;

import counter_bound.platform : isFencedPlatform;

/// The greatest value the backend has handed to the driver for one timeline.
struct CounterBound(P)
if (isFencedPlatform!P)
{
    private P.Atomic!ulong greatest;

    /// Records `value` before the native call that hands it to the driver.
    /// One submitter per timeline: the value only grows.
    void record(ulong value) @safe nothrow @nogc
    {
        P.store!(Order.seqCst)(greatest, value);
        P.fence!(Order.seqCst)();
    }

    /// Whether `counter`, just read from the driver, proves the device lost.
    bool exceeded(ulong counter) const @safe nothrow @nogc
    {
        P.fence!(Order.acquire)();
        return counter > P.load!(Order.seqCst)(greatest);
    }
}

/// The driver's timeline counter, modelled on the CPU.
struct Counter(P)
if (isFencedPlatform!P)
{
    private P.Atomic!ulong value;

    /// The GPU's signal: a plain store.
    void signal(ulong v) @safe nothrow @nogc => P.store!(Order.relaxed)(value, v);

    /// The driver's read: a plain load.
    ulong read() const @safe nothrow @nogc => P.load!(Order.relaxed)(value);
}

/// A submit records the bound, then the GPU signals; a read is never above it.
@("counterBound.bound.recordThenSignal")
@safe nothrow @nogc
unittest
{
    import counter_bound.platform : NativeFenced;

    CounterBound!NativeFenced bound;
    Counter!NativeFenced counter;
    assert(!bound.exceeded(counter.read()));
    bound.record(1);
    assert(!bound.exceeded(counter.read()));
    counter.signal(1);
    assert(!bound.exceeded(counter.read()));
    counter.signal(2); // a value never handed to the driver
    assert(bound.exceeded(counter.read()));
}
