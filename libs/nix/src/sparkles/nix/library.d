/// Nix library lifecycle, version, and global settings.
///
/// $(B Threading & GC model.) $(LREF initNix) (via `nix_libexpr_init` →
/// `nix::initGC`) initializes Nix's Boehm collector and registers the calling
/// thread with it. Every other thread that evaluates, forces or reads a value
/// first registers itself with a `sparkles.nix.gc.GcThreadGuard`. Whether
/// several registered threads may evaluate in one `EvalState` at once depends
/// on the linked Nix: Determinate Nix's evaluator is thread-safe, upstream
/// Nix's is not ($(LREF parallelEvaluation)). Reference counting
/// (`Value` copy/destroy) is thread-safe in both.
///
/// See $(LINK2 ../../../../docs/specs/nix/SPEC.md, SPEC §6).
module sparkles.nix.library;

import std.string : toStringz;

import sparkles.test_runner.attributes : serial, ThreadAffinity;
import sparkles.base.sync.mutex : Mutex;
import sparkles.nix.c;
import sparkles.nix.error;
import sparkles.nix.strings;

private __gshared Mutex _libMutex;
private __gshared bool _initDone;
private __gshared bool _initOk;
private __gshared NixError _initError;

/// Initializes the Nix library (util → store → expr, including the GC), once
/// per process. Idempotent and thread-safe; the first call's result is cached
/// and returned by every subsequent call. Must run before opening a `Store` or
/// building an `EvalState`.
NixResult!void initNix() @trusted
{
    auto held = _libMutex.guard();

    if (!_initDone)
    {
        auto ctx = NixContext.create();
        auto r = checkCall!nix_libexpr_init(ctx);
        _initDone = true;
        _initOk = !r.hasError;
        if (r.hasError)
            _initError = r.error;
    }
    return _initOk ? nixOk() : nixErr!void(_initError);
}

/// The version of the linked libnix, e.g. `"2.35.0"`.
///
/// Wraps `nix_version_get`, which returns a static, NUL-terminated C string and
/// never fails (it needs no prior initialization).
string nixVersion() @trusted nothrow
{
    import core.stdc.string : strlen;

    const(char)* p = nix_version_get();
    if (p is null)
        return null;
    return p[0 .. strlen(p)].idup;
}

/// Whether the linked Nix evaluates one `EvalState` on several threads at
/// once: true for Determinate Nix, false for upstream Nix, whose evaluator
/// is not thread-safe. Determinate Nix is recognized by the
/// `nix::determinateNixVersion` string its `libnixstore` exports, the
/// version `nix --version` prints in parentheses; the C API has no query
/// for it.
bool parallelEvaluation() @trusted nothrow @nogc
    // `const std::string nix::determinateNixVersion` (libstdc++'s C++11 ABI,
    // then libc++'s).
    => globalSymbol("_ZN3nix21determinateNixVersionB5cxx11E") !is null
        || globalSymbol("_ZN3nix21determinateNixVersionE") !is null;

/// The address of the symbol `name` in any image the process has loaded
/// (`dlsym(RTLD_DEFAULT, …)`), or null when none exports it or the platform
/// has no `dlsym`.
///
/// `RTLD_DEFAULT` is null on Linux and the BSDs and `(void*) -2` on Apple's
/// systems, where a null handle finds nothing. druntime's `version (Darwin)`
/// is declared inside its own modules, so the Apple targets are named here.
package(sparkles.nix) void* globalSymbol(scope const(char)* name) @system nothrow @nogc
{
    version (Posix)
    {
        import core.sys.posix.dlfcn : dlsym;

        version (OSX)
            enum void* defaultScope = cast(void*) -2;
        else version (iOS)
            enum void* defaultScope = cast(void*) -2;
        else version (TVOS)
            enum void* defaultScope = cast(void*) -2;
        else version (WatchOS)
            enum void* defaultScope = cast(void*) -2;
        else version (VisionOS)
            enum void* defaultScope = cast(void*) -2;
        else
            enum void* defaultScope = null;
        return dlsym(defaultScope, name);
    }
    else
        return null;
}

@("nix.library.globalSymbol.findsLoadedSymbol")
@system nothrow @nogc
unittest
{
    // libc's `malloc` is loaded in every process; a made-up name is not.
    assert(globalSymbol("malloc") !is null);
    assert(globalSymbol("sparkles_nix_no_such_symbol") is null);
}

/// Runs `dg` with `extra` appended to the `NIX_CONFIG` environment variable,
/// restoring the variable afterwards. Serialized with the other global-setting
/// operations. `nix_eval_state_builder_load` reads `NIX_CONFIG` into the
/// builder's own settings, so this is how settings reach one `EvalState`
/// when the linked Nix lacks `nix_eval_state_builder_set_setting`.
///
/// Changing the environment is not safe against a concurrent `getenv` on
/// another thread; callers build evaluators before starting threads that
/// read the environment.
package NixResult!void withNixConfig(in char[] extra, scope NixResult!void delegate() dg) @trusted
{
    version (Posix)
    {
        import core.stdc.stdlib : getenv;
        import core.sys.posix.stdlib : setenv, unsetenv;
        import std.string : fromStringz;

        auto held = _libMutex.guard();

        const old = getenv("NIX_CONFIG");
        const string saved = old is null ? null : old.fromStringz.idup;
        const string combined = old is null ? extra.idup : saved ~ "\n" ~ extra.idup;
        setenv("NIX_CONFIG", combined.toStringz, 1);
        scope (exit)
        {
            if (old is null)
                unsetenv("NIX_CONFIG");
            else
                setenv("NIX_CONFIG", saved.toStringz, 1);
        }
        return dg();
    }
    else
        return nixErr!void(NixError(NixErrCode.unsupported,
            "per-state settings through NIX_CONFIG need a POSIX environment"));
}

/// Sets a global Nix setting (`nix_setting_set`). Prefix `key` with `extra-` to
/// append rather than replace. Settings are process-global mutable state with
/// no internal locking, so this is serialized and intended for single-threaded
/// startup configuration (e.g. enabling experimental features). Settings only
/// affect `EvalState`s built afterwards.
///
/// ---
/// setSetting("experimental-features", "flakes");
/// ---
NixResult!void setSetting(in char[] key, in char[] value) @trusted
{
    auto held = _libMutex.guard();

    auto ctx = NixContext.create();
    const keyZ = key.toStringz;
    const valZ = value.toStringz;
    return checkCall!nix_setting_set(ctx, keyZ, valZ);
}

/// Reads a global Nix setting (`nix_setting_get`). Returns a `NixError` with
/// code `NixErrCode.key` if the setting is unknown.
NixResult!string getSetting(in char[] key) @trusted
{
    auto held = _libMutex.guard();

    auto ctx = NixContext.create();
    const keyZ = key.toStringz;
    return collectString(ctx, (cb, ud) => nix_setting_get(ctx.ptr, keyZ, cb, ud));
}

@("nix.library.nixVersion.nonEmpty")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    const v = nixVersion();
    assert(v.length > 0, "nix_version_get returned an empty version string");
}

@("nix.library.initNix.idempotent")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    // Idempotent: the second call returns the cached result.
    auto r1 = initNix();
    auto r2 = initNix();
    assert(!r1.hasError, "initNix failed: " ~ (r1.hasError ? r1.error.message : ""));
    assert(!r2.hasError);
}

@("nix.library.setting.roundTrip")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    auto init = initNix();
    assert(!init.hasError);

    // A known setting round-trips; an unknown one yields NixErrCode.key.
    auto set = setSetting("experimental-features", "flakes");
    assert(!set.hasError, set.hasError ? set.error.message : "");

    auto missing = getSetting("this-setting-does-not-exist");
    assert(missing.hasError);
    assert(missing.error.code == NixErrCode.key);
}

@("nix.library.parallelEvaluation.matchesConfiguration")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    // Each test configuration links the Nix it names: a library directory
    // searched before the configuration's `.pc` files would swap them
    // silently, since both name their libraries `libnix*c.so`.
    version (SparklesNixUpstream)
        assert(!parallelEvaluation, "the upstream configuration loaded Determinate Nix");
    else
        assert(parallelEvaluation, "the default configuration loaded upstream Nix, not Determinate Nix");
}
