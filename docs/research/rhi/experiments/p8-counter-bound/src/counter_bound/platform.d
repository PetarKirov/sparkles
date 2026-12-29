/**
A `base.sync` platform policy (DS12) with a fence member.

RHB18's bound needs two standalone fences, and `base.sync`'s platform has no
fence member: its primitives order everything through their atomics. Until
it gains one, `WithFence!(P, fenceImpl)` forwards the atomics the bound uses
to the `base.sync` platform `P` and adds `fence!(o)` from `fenceImpl`, so the
bound is written over one policy and runs over the native, the weakened and
the ablated ones alike.
*/
module counter_bound.platform;

import core.atomic : atomicFence, MemoryOrder;

import sparkles.base.sync.platform : NativePlatform, Order;
import sparkles.base.sync.weak_platform : WeakPlatform;

/// The `core.atomic` order of `o`.
private template memoryOrder(Order o)
{
    static if (o == Order.relaxed)
        enum memoryOrder = MemoryOrder.raw;
    else static if (o == Order.acquire)
        enum memoryOrder = MemoryOrder.acq;
    else static if (o == Order.release)
        enum memoryOrder = MemoryOrder.rel;
    else static if (o == Order.acqRel)
        enum memoryOrder = MemoryOrder.acq_rel;
    else
        enum memoryOrder = MemoryOrder.seq;
}

/// A fence of order `o`: `core.atomic`'s.
void nativeFence(Order o)() @safe nothrow @nogc
{
    static if (o != Order.relaxed)
        atomicFence!(memoryOrder!o)();
}

/// No fence at all: the weakened platform's.
void noFence(Order o)() @safe nothrow @nogc {}

/// `core.atomic`'s fences but those of order `dropped`: an ablation.
template fenceExcept(Order dropped)
{
    void fenceExcept(Order o)() @safe nothrow @nogc
    {
        static if (o != dropped)
            nativeFence!o();
    }
}

/// The `base.sync` platform `P`, with `fence!(o)` from `fenceImpl`.
struct WithFence(P, alias fenceImpl)
{
    /// The platform the atomics come from.
    alias Base = P;

    /// An atomic word, `P`'s.
    alias Atomic(T) = P.Atomic!T;

static:
    pragma(inline, true)
    {
        T load(Order o = Order.seqCst, T)(ref const shared T a) @safe nothrow @nogc
            => P.load!o(a);

        void store(Order o = Order.seqCst, T)(ref shared T a, T v) @safe nothrow @nogc
            => P.store!o(a, v);

        void fence(Order o)() @safe nothrow @nogc => fenceImpl!o();
    }
}

/// Whether `P` provides what the bound needs: `base.sync`'s loads and stores and a fence.
enum bool isFencedPlatform(P) = __traits(compiles, {
    P.Atomic!ulong word;
    ulong v = P.load!(Order.relaxed)(word);
    v = P.load!(Order.seqCst)(word);
    P.store!(Order.relaxed)(word, v);
    P.store!(Order.seqCst)(word, v);
    P.fence!(Order.acquire)();
    P.fence!(Order.seqCst)();
});

/// The production policy: `NativePlatform` and `core.atomic`'s fences.
alias NativeFenced = WithFence!(NativePlatform, nativeFence);

/// The weakened policy: `WeakPlatform` (every ordering relaxed) and no fences.
alias WeakFenced = WithFence!(WeakPlatform, noFence);

/// The ablations: the native policy without the reader's acquire fence,
/// without the writer's sequentially consistent one, and without either (RHB18
/// as worded before RHI-D87).
alias NoReaderFence = WithFence!(NativePlatform, fenceExcept!(Order.acquire));
/// ditto
alias NoWriterFence = WithFence!(NativePlatform, fenceExcept!(Order.seqCst));
/// ditto
alias NoFences = WithFence!(NativePlatform, noFence);

@("counterBound.platform.isFencedPlatform")
@safe pure nothrow @nogc
unittest
{
    static assert(isFencedPlatform!NativeFenced);
    static assert(isFencedPlatform!WeakFenced);
    static assert(isFencedPlatform!NoReaderFence);
    static assert(isFencedPlatform!NoWriterFence);
    static assert(isFencedPlatform!NoFences);
    static assert(!isFencedPlatform!NativePlatform);
}
