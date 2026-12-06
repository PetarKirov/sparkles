/++
What an evaluation read (pipeline CPD13): every read the evaluator made
through a source path, and every path it copied to the store, as Sparkles'
patch on Determinate Nix tells them through `nix_set_source_read_hook`.

The hook is process-wide and Nix calls it from any of its evaluation
threads, some of which the D runtime never saw. So the callback touches no D
garbage-collected memory: it copies each path with `malloc` under a mutex,
and $(LREF stopTracingSourceReads) turns them into D strings on the calling
thread.

A Nix without the patch has no such symbol: $(LREF sourceReadTracingAvailable)
is then false and $(LREF startTracingSourceReads) fails, so a caller that
caches by what was read can fall back to not caching.
+/
module sparkles.nix.trace;

import core.stdc.stdlib : free, malloc, realloc;
import core.stdc.string : memcpy, strlen;

import sparkles.base.sync.mutex : Mutex;
import sparkles.test_runner.attributes : serial, ThreadAffinity;

/// One read: its kind and the path as Nix shows it.
struct SourceRead
{
    /// `file`, `lstat`, `exists`, `readdir`, `readlink` or `tree` (a path
    /// copied to the store whole).
    string op;
    /// The path, such as `/nix/store/<hash>-source/flake.nix`.
    string path;
}

private extern (C) nothrow @nogc
{
    alias ReadHook = void function(const(char)* op, const(char)* path, void* userdata);
    alias SetHookFn = int function(void* context, ReadHook hook, void* userdata);
}

private __gshared Mutex _traceMutex;
private __gshared char*[] _entries; // malloc'd "op\0path\0", in a malloc'd array
private __gshared size_t _count;
private __gshared SetHookFn _setHook;
private __gshared bool _resolved;

private SetHookFn resolve() @trusted nothrow @nogc
{
    if (!_resolved)
    {
        version (Posix)
        {
            import core.sys.posix.dlfcn : dlsym;

            version (Darwin)
                enum void* defaultScope = cast(void*) -2;
            else
                enum void* defaultScope = null; // RTLD_DEFAULT
            _setHook = cast(SetHookFn) dlsym(defaultScope, "nix_set_source_read_hook");
        }
        _resolved = true;
    }
    return _setHook;
}

private extern (C) void recordRead(const(char)* op, const(char)* path, void*) nothrow @nogc
{
    const opLen = strlen(op), pathLen = strlen(path);
    auto entry = cast(char*) malloc(opLen + pathLen + 2);
    if (entry is null)
        return;
    memcpy(entry, op, opLen + 1);
    memcpy(entry + opLen + 1, path, pathLen + 1);

    auto held = _traceMutex.guard();
    if (_count == _entries.length)
    {
        const capacity = _entries.length ? _entries.length * 2 : 1024;
        auto grown = cast(char**) realloc(_entries.ptr, capacity * (char*).sizeof);
        if (grown is null)
        {
            free(entry);
            return;
        }
        _entries = grown[0 .. capacity];
    }
    _entries[_count++] = entry;
}

/// Whether the linked Nix can tell what an evaluation reads.
bool sourceReadTracingAvailable() @trusted nothrow @nogc => resolve() !is null;

/**
Start recording every source read in this process. False when the linked
Nix lacks the hook. Reads recorded by an earlier, unstopped trace are kept.
*/
bool startTracingSourceReads() @trusted nothrow @nogc
{
    auto set = resolve();
    if (set is null)
        return false;
    return set(null, &recordRead, null) == 0;
}

/**
Stop recording and return what was read, each `(op, path)` once, sorted.
Empty when nothing was recorded.
*/
SourceRead[] stopTracingSourceReads() @trusted
{
    import std.algorithm.sorting : sort;
    import std.algorithm.iteration : uniq;
    import std.array : array;
    import std.conv : to;

    if (auto set = resolve())
        set(null, null, null);
    SourceRead[] reads;
    {
        auto held = _traceMutex.guard();
        foreach (entry; _entries[0 .. _count])
        {
            const op = entry.to!string;
            const path = (entry + op.length + 1).to!string;
            reads ~= SourceRead(op, path);
            free(entry);
        }
        free(_entries.ptr);
        _entries = null;
        _count = 0;
    }
    return reads.sort!((a, b) => a.path < b.path || (a.path == b.path && a.op < b.op)).uniq.array;
}

// Upstream Nix has no hook; the default configuration links the patched
// Determinate Nix, so there the hook must be found.
version (SparklesNixUpstream) {} else
@("nix.trace.recordsEvaluatedFiles")
@serial(threadAffinity: ThreadAffinity.mainThread) @system
unittest
{
    import std.algorithm.searching : any, endsWith;
    import std.file : mkdirRecurse, tempDir, write;
    import std.path : buildPath;
    import sparkles.nix.eval : EvalStateBuilder;
    import sparkles.nix.library : initNix;
    import sparkles.nix.store : Store;

    assert(sourceReadTracingAvailable, "the default configuration links Nix with the source read hook");
    assert(!initNix().hasError);
    auto store = Store.open("dummy://");
    assert(!store.hasError);
    auto builder = EvalStateBuilder.create(store.value);
    auto es = builder.build();
    assert(!es.hasError);

    const dir = buildPath(tempDir, "sparkles-nix-trace-test");
    mkdirRecurse(dir);
    write(buildPath(dir, "a.nix"), "import ./b.nix + 1");
    write(buildPath(dir, "b.nix"), "41");

    assert(startTracingSourceReads());
    auto v = es.value.eval("import " ~ buildPath(dir, "a.nix"));
    assert(!v.hasError, v.hasError ? v.error.message : "");
    assert(!es.value.force(v.value).hasError);
    const reads = stopTracingSourceReads();
    assert(reads.any!(r => r.path.endsWith("/a.nix")), "the imported file");
    assert(reads.any!(r => r.path.endsWith("/b.nix")), "the file it imports");
    assert(stopTracingSourceReads().length == 0, "stopping again finds nothing new");
}
