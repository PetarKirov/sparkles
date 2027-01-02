/**
The fork seam of store memory model ST36: whether a store value still runs
in the process that made it.
*/
module sparkles.store.fork_guard;

import core.atomic : atomicLoad, atomicOp, atomicStore, cas;

/**
What tells one process from a child forked from it. Any field changing
means another process (ST36):

- `marker`: the address of a page holding a nonzero value, which the kernel
    zeroes in every child that copies the address space (`MADV_WIPEONFORK` on
    Linux, `minherit(INHERIT_ZERO)` on FreeBSD; macOS has none), before any
    child code runs, whether or not the fork ran handlers. A child that finds
    its inherited page zeroed maps a page of its own, at another address, and
    never writes the old one. Zero where the process could not set one up.
- `epoch`: moved by a handler run in every child that runs fork handlers
    (`pthread_atfork`).
- `pid`: the process id. A child in a new PID namespace can keep its
    parent's, which the other two catch.
*/
struct ForkIdentity
{
    ulong marker; ///
    ulong epoch;  ///
    long pid;     ///
}

/// Where a guard reads the current identity: `processIdentity`, or a test's.
alias IdentitySource = ForkIdentity function() @safe nothrow @nogc;

/// Whether this process has a wipe-on-fork marker page (one could be set up).
bool markerSupported() @trusted nothrow @nogc => currentMarker() != 0;

/// The identity of the calling process.
ForkIdentity processIdentity() @trusted nothrow @nogc
{
    version (Posix)
    {
        import core.sys.posix.unistd : getpid;
        return ForkIdentity(currentMarker(), atomicLoad(forkEpoch), getpid());
    }
    else version (Windows)
    {
        import core.sys.windows.winbase : GetCurrentProcessId;
        return ForkIdentity(0, atomicLoad(forkEpoch), GetCurrentProcessId());
    }
    else
        return ForkIdentity(0, atomicLoad(forkEpoch), 0);
}

/**
The identity a store value was made in, checked before each of its
operations (ST36). The source is a seam: the store passes
`processIdentity`, and a test can pass its own to act out a fork.
*/
struct ForkGuard
{
    private ForkIdentity made;
    private IdentitySource source;

    /// A guard for the identity `source` reports now.
    static ForkGuard make(IdentitySource source = &processIdentity) @safe nothrow @nogc
        => ForkGuard(source(), source);

    /// Whether the current identity is still the one the guard was made in.
    bool stillOwner() const @safe nothrow @nogc => source() == made;

    /// Whether the guard was made, and the current identity is no longer
    /// its own: a process forked from the one that made it. False for an
    /// empty (`.init`) guard.
    bool inForkedChild() const @safe nothrow @nogc => source !is null && !stillOwner;
}

version (linux)
    private extern (C) int madvise(void*, size_t, int) nothrow @nogc;

private shared ulong forkEpoch;

/// The exit status of a child forked from inside a store operation, which
/// the store's fork handler ends at once (ST36).
enum int forkedInOperationStatus = 70;

// ST36: this thread's store operations in progress. A thread is the
// execution context: the store's operations do not yield to another fiber
// of their thread midway, so a fiber's count is its thread's.
private size_t opsInProgress;

/// How many store operations this thread has in progress (ST36).
size_t operationsInProgress() @safe nothrow @nogc => opsInProgress;

/**
ST36: counts a store operation in progress on this thread until the value
returned is destroyed. Enter before the operation's fork check, and keep it
until after the operation's last effect: a child forked meanwhile, by a
fork that runs handlers, ends at once.
*/
OperationInProgress enterOperation() @safe nothrow @nogc
{
    ++opsInProgress;
    return OperationInProgress(true);
}

/// ditto
struct OperationInProgress
{
    private bool counted;

    @disable this(this);

    ~this() @safe nothrow @nogc
    {
        if (counted)
            --opsInProgress;
    }
}
// This process's marker page, holding 1; null where none could be set up.
// One for all threads.
private shared ulong* markerPage; // the pointer is shared too

// This process's marker: the address of its page, or 0 without one. A
// descendant finds the page it inherited zeroed and maps its own; the old one
// stays mapped and zero, so no later page has its address, and an inherited
// guard naming it never matches again.
private ulong currentMarker() @trusted nothrow @nogc
{
    for (;;)
    {
        auto page = atomicLoad(markerPage);
        if (page is null)
            return 0;
        if (atomicLoad(*page) != 0)
            return cast(ulong) page;
        auto fresh = mapMarkerPage();
        if (cas(&markerPage, page, fresh))
            return fresh is null ? 0 : cast(ulong) fresh;
        unmapMarkerPage(fresh); // another thread replaced it first
    }
}

version (Posix)
{
    // A page the kernel zeroes in every child, holding 1; null if it cannot
    // be set up.
    private shared(ulong)* mapMarkerPage() @trusted nothrow @nogc
    {
        import core.sys.posix.sys.mman : mmap, MAP_ANON, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;

        const size = pageSize();
        auto p = mmap(null, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED)
            return null;
        // macOS has no inheritance that zeroes a page (xnu's `vm_inherit.h`
        // stops at `VM_INHERIT_DONATE_COPY`), so it keeps no marker.
        bool wiped;
        version (linux)
        {
            enum MADV_WIPEONFORK = 18; // Linux 4.14
            wiped = madvise(p, size, MADV_WIPEONFORK) == 0;
        }
        else version (FreeBSD)
        {
            import core.sys.freebsd.sys.mman : minherit;
            enum INHERIT_ZERO = 3;
            wiped = minherit(p, size, INHERIT_ZERO) == 0;
        }
        auto page = cast(shared(ulong)*) p;
        if (!wiped)
        {
            unmapMarkerPage(page);
            return null;
        }
        atomicStore(*page, 1);
        return page;
    }

    private void unmapMarkerPage(shared(ulong)* page) @trusted nothrow @nogc
    {
        import core.sys.posix.sys.mman : munmap;

        if (page !is null)
            munmap(cast(void*) page, pageSize());
    }

    private size_t pageSize() @trusted nothrow @nogc
    {
        import core.sys.posix.unistd : sysconf, _SC_PAGESIZE;

        return cast(size_t) sysconf(_SC_PAGESIZE);
    }

    // The store's child handler: moves the epoch, and ends a child forked
    // from inside a store operation at once (ST36).
    private extern (C) void moveForkEpoch() nothrow @nogc
    {
        import core.sys.posix.unistd : _exit;

        if (opsInProgress != 0)
            _exit(forkedInOperationStatus);
        atomicOp!"+="(forkEpoch, 1);
    }

    shared static this()
    {
        import core.sys.posix.pthread : pthread_atfork;

        const failed = pthread_atfork(null, null, &moveForkEpoch);
        assert(failed == 0, "pthread_atfork failed");
        atomicStore(markerPage, mapMarkerPage());
    }
}
else
{
    private shared(ulong)* mapMarkerPage() @safe nothrow @nogc => null;
    private void unmapMarkerPage(shared(ulong)*) @safe nothrow @nogc {}
}

@("store.forkGuard.ST36.sameProcess")
@safe nothrow @nogc unittest
{
    const guard = ForkGuard.make();
    assert(guard.stillOwner);
}

version (unittest)
{
    // A test's own process identity, per thread (D's module variables are).
    private ForkIdentity testIdentity;
    private ForkIdentity readTestIdentity() @safe nothrow @nogc => testIdentity;
}

@("store.forkGuard.ST36.seamProcessId")
@safe nothrow @nogc unittest
{
    testIdentity = ForkIdentity(marker: 7, epoch: 3, pid: 100);
    const guard = ForkGuard.make(&readTestIdentity);
    assert(guard.stillOwner);
    // A child in another process: same epoch (a fork that ran no handlers).
    testIdentity.pid = 101;
    assert(!guard.stillOwner);
}

@("store.forkGuard.ST36.seamEpoch")
@safe nothrow @nogc unittest
{
    testIdentity = ForkIdentity(marker: 7, epoch: 3, pid: 100);
    const guard = ForkGuard.make(&readTestIdentity);
    // A child in a new PID namespace: same process id, handlers ran.
    testIdentity.epoch = 4;
    assert(!guard.stillOwner);
}

version (Posix)
@("store.forkGuard.ST36.realFork")
@system unittest
{
    import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED;
    import core.sys.posix.unistd : _exit, fork;

    const guard = ForkGuard.make();
    const before = processIdentity();
    const pid = fork();
    assert(pid >= 0, "fork failed");
    if (pid == 0)
    {
        // The child: its handler moved the epoch, and its process id differs.
        const now = processIdentity();
        int status = guard.stillOwner ? 1 : 0;
        if (now.epoch != before.epoch + 1)
            status |= 2;
        if (now.pid == before.pid)
            status |= 4;
        _exit(status);
    }
    int status;
    assert(waitpid(pid, &status, 0) == pid);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(guard.stillOwner, "the parent is still the owner");
}

@("store.forkGuard.ST36.seamMarker")
@safe nothrow @nogc unittest
{
    testIdentity = ForkIdentity(marker: 7, epoch: 3, pid: 1);
    const guard = ForkGuard.make(&readTestIdentity);
    // A descendant through forks that ran no handlers, in a new PID
    // namespace: the same epoch and process id, but its marker was wiped.
    testIdentity.marker = 9;
    assert(!guard.stillOwner);
}

version (linux)
{
    version (unittest)
    {

        // A fork by a raw `clone`, which runs no fork handlers: the child's
        // status from `child`, which must return 0, or skips where there is no
        // raw clone or no wipe-on-fork.
        private void inHandlerlessChild(scope int delegate() @system nothrow @nogc child) @system
        {
            import core.stdc.config : c_long;
            import core.sys.linux.unistd : syscall;
            import core.sys.posix.signal : SIGCHLD;
            import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED;
            import core.sys.posix.unistd : _exit;
            import sparkles.test_runner.skip : skipTest;

            version (X86_64) enum c_long sysClone = 56;
            else version (AArch64) enum c_long sysClone = 220;
            else enum c_long sysClone = -1;

            static if (sysClone < 0)
                skipTest("no raw clone number for this architecture");
            else
            {
                if (!markerSupported)
                    skipTest("wipe-on-fork is unavailable (Linux before 4.14)");
                const pid = cast(int) syscall(sysClone, cast(c_long) SIGCHLD, 0, 0, 0, 0);
                assert(pid >= 0, "clone failed");
                if (pid == 0)
                    _exit(child());
                int status;
                assert(waitpid(pid, &status, 0) == pid);
                assert(WIFEXITED(status), "the child did not exit");
                assert(WEXITSTATUS(status) == 0, "the child reported a failure");
            }
        }
    }

    @("store.forkGuard.ST36.handlerlessFork")
    @system unittest
    {
        // A raw clone runs no fork handlers: the epoch stays, but the kernel
        // wiped the marker page, so the inherited guard refuses.
        const guard = ForkGuard.make();
        const before = processIdentity();
        inHandlerlessChild(() {
            const now = processIdentity();
            int status = guard.stillOwner ? 1 : 0;
            if (now.epoch != before.epoch)
                status |= 2;
            if (now.marker == before.marker || now.marker == 0)
                status |= 4;
            return status;
        });
        assert(guard.stillOwner);
    }

    @("store.forkGuard.ST36.inheritedPageStaysWiped")
    @system unittest
    {
        // A descendant that asks for its identity does not refill the page an
        // inherited guard names, so no chance (an equal random draw, a
        // repeated clock reading) can make that guard match there again.
        auto inherited = atomicLoad(markerPage);
        inHandlerlessChild(() {
            const now = processIdentity();
            int status = atomicLoad(*inherited) != 0 ? 1 : 0;
            if (now.marker == cast(ulong) inherited)
                status |= 2;
            if (processIdentity() != now)
                status |= 4; // its own marker is stable
            return status;
        });
        assert(atomicLoad(*inherited) != 0, "the parent's page is untouched");
    }
}

/// ST36: a child forked, with handlers, from inside a store operation ends
/// at once in the store's child handler, with `forkedInOperationStatus`;
/// one forked outside any operation runs on.
@("store.forkGuard.ST36.forkInsideAnOperationEnds")
@system unittest
{
    version (Posix)
    {
        import core.sys.posix.sys.wait : waitpid, WEXITSTATUS, WIFEXITED;
        import core.sys.posix.unistd : _exit, fork;

        int statusOfFork()
        {
            const pid = fork();
            if (pid == 0)
                _exit(0); // reached only if the handler let the child run
            assert(pid > 0);
            int status;
            assert(waitpid(pid, &status, 0) == pid);
            assert(WIFEXITED(status));
            return WEXITSTATUS(status);
        }

        assert(statusOfFork() == 0);
        {
            auto op = enterOperation();
            assert(operationsInProgress == 1);
            assert(statusOfFork() == forkedInOperationStatus);
        }
        assert(operationsInProgress == 0);
        assert(statusOfFork() == 0);
    }
}
