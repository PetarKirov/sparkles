/// Registration of threads with Nix's garbage collector.
///
/// Nix allocates every value on a Boehm–Demers–Weiser collector that scans,
/// and stops during a collection, only the threads registered with it. The
/// thread that runs $(REF initNix, sparkles,nix,library) is registered by
/// Nix itself; any other thread that evaluates, forces or reads a value must
/// hold a $(LREF GcThreadGuard) for as long as it does.
///
/// The Nix C API has no thread-registration entry point, so this module binds
/// the collector's own (`GC_get_stack_base`, `GC_register_my_thread`,
/// `GC_unregister_my_thread`, `GC_thread_is_registered`). They are resolved
/// at run time from the process's global symbol scope rather than linked:
/// the collector that answers is then, by construction, the one the loaded
/// `libnixexpr` uses, never a second copy of `libgc` that a link line could
/// add (Determinate Nix needs its own patched collector).
///
/// See $(LINK2 ../../../../docs/specs/nix/SPEC.md, SPEC §6.3).
module sparkles.nix.gc;

import sparkles.test_runner.attributes : serial, ThreadAffinity;
import sparkles.nix.error;
import sparkles.nix.library : initNix;

/// `struct GC_stack_base` of `<gc/gc.h>` for targets other than IA-64 and
/// E2K (whose register stack adds a second field): the cold end of the
/// calling thread's stack.
private struct GcStackBase
{
    void* memBase;
}

// `<gc/gc.h>` result codes.
private enum : int
{
    gcSuccess = 0,
    gcDuplicate = 1,
    gcNoThreads = 2,
    gcUnimplemented = 3,
}

private extern (C) nothrow @nogc
{
    alias GetStackBaseFn = int function(GcStackBase*);
    alias RegisterMyThreadFn = int function(const(GcStackBase)*);
    alias UnregisterMyThreadFn = int function();
    alias ThreadIsRegisteredFn = int function();
}

/// The collector's thread-registration functions, as the loaded `libgc`
/// exports them.
private struct GcApi
{
    GetStackBaseFn getStackBase;
    RegisterMyThreadFn registerMyThread;
    UnregisterMyThreadFn unregisterMyThread;
    ThreadIsRegisteredFn threadIsRegistered;

    bool complete() const @safe pure nothrow @nogc
        => getStackBase !is null && registerMyThread !is null
        && unregisterMyThread !is null && threadIsRegistered !is null;
}

private __gshared GcApi _gc;
private shared bool _gcResolved;

/// Resolves the collector's functions once. Only meaningful after
/// `initNix`, which loads and initializes the collector.
private ref const(GcApi) gcApi() @trusted nothrow @nogc
{
    import core.atomic : atomicLoad, atomicStore;

    if (!atomicLoad(_gcResolved))
    {
        version (Posix)
        {
            import core.sys.posix.dlfcn : dlsym;

            version (Darwin)
                enum void* defaultScope = cast(void*) -2;
            else
                enum void* defaultScope = null; // RTLD_DEFAULT

            GcApi api;
            api.getStackBase = cast(GetStackBaseFn) dlsym(defaultScope, "GC_get_stack_base");
            api.registerMyThread = cast(RegisterMyThreadFn) dlsym(defaultScope, "GC_register_my_thread");
            api.unregisterMyThread = cast(UnregisterMyThreadFn) dlsym(defaultScope, "GC_unregister_my_thread");
            api.threadIsRegistered = cast(ThreadIsRegisteredFn) dlsym(defaultScope, "GC_thread_is_registered");
            // Racing resolvers find the same addresses: the store is idempotent.
            _gc = api;
        }
        atomicStore(_gcResolved, true);
    }
    return _gc;
}

/// Whether the loaded Nix runs a collector whose threads this module can
/// register. False when Nix was built without Boehm GC (its stacks then need
/// no registration) or the symbols are not exported.
bool gcThreadRegistrationAvailable() @safe
{
    if (initNix().hasError)
        return false;
    return gcApi().complete;
}

/// Whether the calling thread is registered with Nix's collector.
bool isGcRegisteredThread() @trusted
{
    if (!gcThreadRegistrationAvailable)
        return false;
    return gcApi().threadIsRegistered() != 0;
}

/// Registers the calling thread with Nix's collector for the guard's
/// lifetime.
///
/// $(UL
///   $(LI A thread that is already registered (the thread that ran
///        `initNix`, or one holding another guard) gets a guard that owns
///        nothing: its destruction leaves the registration in place.)
///   $(LI Otherwise the guard registers the thread, with the stack base the
///        collector computes for it, and unregisters it on destruction.)
///   $(LI A guard that failed carries the reason in $(LREF status) and owns
///        nothing; the thread must then not touch Nix values.)
/// )
///
/// The guard is move-only and belongs to the thread that made it: destroying
/// it on another thread is a programming error. While registered, the thread
/// must not hold the only reference to a Nix value in memory the collector
/// does not scan (the D heap, `malloc`); `Value` handles are reference
/// counted by Nix and so are safe anywhere.
struct GcThreadGuard
{
    private bool _owns;
    private NixError _error;

    @disable this(this);

    /// Registers the calling thread unless it is registered already.
    static GcThreadGuard enter() @trusted
    {
        GcThreadGuard g;
        auto init = initNix();
        if (init.hasError)
        {
            g._error = init.error;
            return g;
        }
        const api = gcApi();
        if (!api.complete)
        {
            g._error = NixError(NixErrCode.unsupported,
                "the loaded Nix exports no Boehm GC thread registration");
            return g;
        }
        if (api.threadIsRegistered() != 0)
            return g;

        GcStackBase sb;
        if (api.getStackBase(&sb) != gcSuccess)
        {
            g._error = NixError(NixErrCode.unsupported,
                "GC_get_stack_base cannot find this thread's stack");
            return g;
        }
        switch (api.registerMyThread(&sb))
        {
        case gcSuccess:
            g._owns = true;
            return g;
        case gcDuplicate:
            return g;
        default:
            g._error = NixError(NixErrCode.unsupported,
                "GC_register_my_thread refused the thread (collector built without threads?)");
            return g;
        }
    }

    ~this() @trusted nothrow @nogc
    {
        if (_owns)
            cast(void) gcApi().unregisterMyThread();
        _owns = false;
    }

    /// Whether this guard registered the thread and will unregister it.
    bool ownsRegistration() const @safe pure nothrow @nogc => _owns;

    /// Success when the thread is registered (by this guard or before it),
    /// otherwise the reason it is not.
    NixResult!void status() const @safe
        => _error.code == NixErrCode.ok ? nixOk() : nixErr!void(_error);
}

@("nix.gc.GcThreadGuard.initThread")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    // `initNix` registered the main thread, so its guard owns nothing.
    auto g = GcThreadGuard.enter();
    assert(!g.status.hasError, g.status.hasError ? g.status.error.message : "");
    assert(!g.ownsRegistration);
    assert(isGcRegisteredThread);
}

@("nix.gc.GcThreadGuard.otherThread")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    import core.thread : Thread;

    assert(!initNix().hasError);
    bool before, during, owned, after;
    string error;
    auto t = new Thread({
        before = isGcRegisteredThread;
        {
            auto g = GcThreadGuard.enter();
            if (g.status.hasError)
                error = g.status.error.message;
            owned = g.ownsRegistration;
            during = isGcRegisteredThread;
            // A nested guard sees the registration and owns nothing.
            auto nested = GcThreadGuard.enter();
            assert(!nested.ownsRegistration);
        }
        after = isGcRegisteredThread;
    });
    t.start();
    t.join();
    assert(error is null, error);
    assert(!before && during && owned && !after);
}
