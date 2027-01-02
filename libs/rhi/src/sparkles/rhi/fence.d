/**
`sparkles.base.sync`'s platform policy with a standalone fence.

RHB18's bound separates the driver's calls from the library's atomics, which
only a fence can do. `sparkles.base.sync`'s platforms order through their
atomics alone, so $(LREF WithFence) forwards a platform's operations and adds
`fence!order`. The observation protocol (`sparkles.rhi.observation`) is written
over the result: the native one in the library, and the interleaving model, the
weakened platform and the ablations in its tests.
*/
module sparkles.rhi.fence;

import sparkles.base.sync.platform : failureOrder, NativePlatform, Order;

/// The platform `P`, with `fence!order` from `fenceImpl`.
struct WithFence(P, alias fenceImpl)
{
    /// An atomic word of `P`.
    alias Atomic(T) = P.Atomic!T;

static:
    pragma(inline, true)
    {
        auto load(Order o = Order.seqCst, A)(ref A a) => P.load!o(a);

        void store(Order o = Order.seqCst, A, V)(ref A a, V v) => P.store!o(a, v);

        bool cas(Order s = Order.seqCst, A, T)(ref A a, ref T expected, T desired)
            => P.cas!(s, failureOrder!s)(a, expected, desired);

        void fence(Order o)() => fenceImpl!o();
    }
}

/// A fence of order `o`.
void nativeFence(Order o)() @safe nothrow @nogc
{
    import core.atomic : atomicFence, MemoryOrder;

    static if (o == Order.acquire)
        atomicFence!(MemoryOrder.acq)();
    else static if (o == Order.release)
        atomicFence!(MemoryOrder.rel)();
    else static if (o == Order.acqRel)
        atomicFence!(MemoryOrder.acq_rel)();
    else static if (o == Order.seqCst)
        atomicFence!(MemoryOrder.seq)();
}

/// The library's platform.
alias FencedPlatform = WithFence!(NativePlatform, nativeFence);
