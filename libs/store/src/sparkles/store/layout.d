/**
The layout lock, store memory model ST28: every opener of layout `N` holds a
shared lock on `v<N>.lock` in the top directory while it uses `v<N>/`, and a
collection of an older layout sets it aside only under an exclusive one.

Works on the store's top directory through a `Dir` of any backend that
offers file locks (VFB10), so the races are tested on `MemVfs`.
*/
module sparkles.store.layout;

import core.lifetime : move;
import std.conv : text;
import std.traits : lvalueOf;

import sparkles.base.io.errors : ErrorKind, IoError, IoErrorStage, OpKind;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, hasRights, LockKind, OpenMode, Rights, StatMask;
import sparkles.store.mounts : deviceOf, inTheTree;
import sparkles.store.seal : removeSealed;
import sparkles.store.fork_guard : ForkGuard, IdentitySource, processIdentity;
import sparkles.store.gated : Exempt, exempt;

@safe:

/// The name of layout `n`'s directory in the top directory.
string layoutDirName(uint n) pure => text("v", n);

/// The name of layout `n`'s lock file in the top directory (ST28).
string layoutLockName(uint n) pure => text("v", n, ".lock");

/// The prefix of a layout set aside for deletion (ST28).
enum string asidePrefix = ".collecting-v";

/**
A shared lock on a layout's lock file, held while the layout is open
(ST28). Move-only. In a process forked from the one that took it (ST36),
`close` and the destructor abandon the descriptor rather than close it.
*/
struct LayoutLock(D)
{
    private alias F = typeof(lvalueOf!D.openFile!(OpenMode(Access.read))("").value);

    private F file;
    private ForkGuard guard;
    private bool held;

    @disable this(this);

    ~this()
    {
        if (held && !guard.stillOwner)
            file.abandon();
    }

    /// Whether the lock is held, in the process that took it.
    bool usable() const nothrow @nogc => held && guard.stillOwner;

    /**
    ST28: takes a shared lock on `v<n>.lock` in `top`, waiting for a
    collection that holds it exclusively. A writable opener creates the
    lock file when it is missing; a read-only one that finds none has no
    store, and fails with `notFound`. Call before opening `v<n>/`.
    */
    static bool take(T)(ref T top, uint n, bool writable, ref LayoutLock l, out IoError error,
        IdentitySource identity = &processIdentity)
    {
        const name = layoutLockName(n);
        // ST32: the lock file lies in the top directory's tree.
        ulong device;
        if (!deviceOf(top, device))
        {
            error = IoError(ErrorKind.other, 0, OpKind.statAt, IoErrorStage.completion,
                "the store's top directory cannot be stat-ed");
            return false;
        }
        foreach (attempt; 0 .. 3)
        {
            auto f = top.openFile!(OpenMode(Access.read))(name);
            static if (hasRights(T.rights, Rights.create))
                if (f.hasError && f.error.kind == ErrorKind.notFound && writable)
                {
                    auto made = top.exempt!(Exempt.open).openFile!(OpenMode(Access.read, Disposition.createNew))(name);
                    if (made.hasError && made.error.kind == ErrorKind.exists)
                        continue; // another opener made it meanwhile
                    if (made.hasError)
                    {
                        error = made.error;
                        return false;
                    }
                    return lockAndKeep(made.value, l, error, identity, device);
                }
            if (f.hasError)
            {
                error = f.error;
                return false;
            }
            return lockAndKeep(f.value, l, error, identity, device);
        }
        error = IoError(ErrorKind.other, 0, OpKind.openAt, IoErrorStage.completion,
            "the layout lock file kept appearing and vanishing");
        return false;
    }

    private static bool lockAndKeep(F2)(ref F2 f, ref LayoutLock l, out IoError error,
        IdentitySource identity, ulong device)
    {
        // ST32: on the top directory's device, and no mount root (a file
        // bind-mounted over the lock is one).
        if (!inTheTree(f, device))
        {
            error = IoError(ErrorKind.other, 0, OpKind.statAt, IoErrorStage.completion,
                "the layout lock is not in the store's one tree (ST32)");
            return false;
        }
        auto locked = f.lock(LockKind.shared_, true);
        if (locked.hasError)
        {
            error = locked.error;
            return false;
        }
        static if (is(F2 == F))
            l.file = move(f);
        else
            static assert(0, "one file type for both opens");
        l.guard = ForkGuard.make(identity);
        l.held = true;
        return true;
    }

    /// Drops the lock and closes its descriptor; in a forked child (ST36),
    /// abandons it instead.
    IoError close()
    {
        if (!held)
            return IoError.init;
        held = false;
        if (!guard.stillOwner)
        {
            file.abandon();
            return IoError.init;
        }
        auto unlocked = file.unlock();
        auto closed = file.close();
        return unlocked.hasError ? unlocked.error : closed.hasError ? closed.error : IoError.init;
    }
}

/// What `setAside` did with a layout (ST28).
enum SetAside : ubyte
{
    inUse,      /// another process holds its lock: left alone
    recent,     /// unused for too short a time: left alone
    noLock,     /// it has no lock file (an older layout, ST29): left alone
    setAside,   /// renamed aside, its lock released, the top directory flushed
    unflushed,  /// renamed aside, but the flush failed: not to be deleted yet
    failed,     /// the lock or the rename failed: left alone
}

/// The points of `setAside` a test may act between.
enum SetAsideStep : ubyte
{
    locked,  /// the exclusive lock is held, before deciding again
    renamed, /// the layout is aside, the lock still held
}

/**
ST28: sets layout `n` aside for deletion. Takes an exclusive lock on its
lock file without waiting, then, holding it, asks `unused` whether the
layout has been unused for long enough (build graph BGS10), and only then
renames `v<n>` to `.collecting-v<n>-<owner>-<counter>` without replacing.
It releases the lock after the rename, then flushes the top directory. The
caller deletes the aside (`deleteAside`) only on `SetAside.setAside`.
`counter` is the owner's own, never used for another aside. `aside`
receives the name.
*/
SetAside setAside(D)(ref D top, uint n, scope const(char)[] owner, ulong counter,
    scope bool delegate() @safe unused, out string aside,
    scope void delegate(SetAsideStep) @safe step = null)
{
    auto f = top.openFile!(OpenMode(Access.read))(layoutLockName(n));
    if (f.hasError)
        return f.error.kind == ErrorKind.notFound ? SetAside.noLock : SetAside.failed;
    auto locked = f.value.lock(LockKind.exclusive, false);
    if (locked.hasError)
        return locked.error.kind == ErrorKind.wouldBlock ? SetAside.inUse : SetAside.failed;
    if (step)
        step(SetAsideStep.locked);
    if (!unused())
        return SetAside.recent;
    const name = text(asidePrefix, n, "-", owner, "-", counter);
    if (top.exempt!(Exempt.layout).renameNoReplaceAt(layoutDirName(n), top, name).hasError)
        return SetAside.failed;
    aside = name;
    if (step)
        step(SetAsideStep.renamed);
    cast(void) f.value.unlock();
    cast(void) f.value.close();
    return top.sync().hasError ? SetAside.unflushed : SetAside.setAside;
}

/**
ST28: deletes the aside `name` in `top`. Opens it, refusing anything but
the directory the name holds (no link is followed), flushes the top
directory after that open, so the rename that made the aside is durable
before anything in it goes, then empties it through the handle opened and
removes it. Any collector may delete an aside of layout 8 or later: it is
unreachable once made. False when it is not an aside, or any step failed.
*/
bool deleteAside(D)(ref D top, scope const(char)[] name)
{
    if (name.length <= asidePrefix.length || name[0 .. asidePrefix.length] != asidePrefix)
        return false;
    auto named = top.statAt(name, StatMask.identity);
    if (named.hasError || named.value.kind != EntryKind.directory)
        return false;
    auto d = top.walk(name);
    if (d.hasError)
        return false;
    auto opened = d.value.stat(StatMask.identity);
    if (opened.hasError || opened.value.device != named.value.device
        || opened.value.inode != named.value.inode)
        return false;
    if (top.sync().hasError)
        return false;
    string[] names;
    {
        auto listing = d.value.list();
        if (listing.hasError)
            return false;
        while (true)
        {
            auto more = listing.value.next();
            if (more.hasError)
                return false;
            if (!more.value)
                break;
            names ~= listing.value.front.name.idup;
        }
    }
    foreach (entry; names)
        if (removeSealed!(Exempt.layout)(d.value, entry).hasError)
            return false;
    return !top.exempt!(Exempt.layout).rmdirAt(name).hasError;
}

version (unittest)
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.mem : MemNode, MemVfs;
    import sparkles.store.fork_guard : ForkIdentity;

    private alias MemDir = typeof(openRoot!(Rights.all)(lvalueOf!(MemVfs*), "", ambientAuthority()).value);

    private MemVfs* testVfs() @safe => new MemVfs(new MemNode[256], new ubyte[1 << 16]);

    private ForkIdentity testIdentity = ForkIdentity(1, 1, 1);
    private ForkIdentity readTestIdentity() @safe nothrow @nogc => testIdentity;
}

/// ST28: a writable opener creates the lock file and holds it shared, with
/// other openers; a read-only opener without one has no store.
@("store.layout.ST28.sharedLock")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("top");
    auto top = openRoot!(Rights.all)(v, "top", ambientAuthority());
    LayoutLock!MemDir ro, a, b;
    IoError e;
    assert(!LayoutLock!MemDir.take(top.value, 7, false, ro, e));
    assert(e.kind == ErrorKind.notFound && !v.exists("top/v7.lock"));
    assert(LayoutLock!MemDir.take(top.value, 7, true, a, e), e.context);
    assert(v.exists("top/v7.lock") && a.usable);
    assert(LayoutLock!MemDir.take(top.value, 7, true, b, e), e.context);
    assert(LayoutLock!MemDir.take(top.value, 7, false, ro, e), e.context);
    assert(a.close() == IoError.init && b.close() == IoError.init && ro.close() == IoError.init);
    // The lock file is never removed.
    assert(v.exists("top/v7.lock"));
}

/// ST28: a layout in use, or used too recently, stays; one unused for long
/// enough is set aside under its lock, the top directory flushed, and its
/// aside deleted.
@("store.layout.ST28.setAside")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("top/v6");
    v.writeFile("top/v6/results/k/record", cast(const(ubyte)[]) "r");
    auto top = openRoot!(Rights.all)(v, "top", ambientAuthority());
    string aside;
    // No lock file: an older layout this rule does not collect (ST29).
    assert(setAside(top.value, 6, "o", 0, () => true, aside) == SetAside.noLock);
    v.writeFile("top/v6.lock", null);

    LayoutLock!MemDir user;
    IoError e;
    assert(LayoutLock!MemDir.take(top.value, 6, true, user, e), e.context);
    assert(setAside(top.value, 6, "o", 0, () => true, aside) == SetAside.inUse);
    assert(user.close() == IoError.init);
    assert(setAside(top.value, 6, "o", 0, () => false, aside) == SetAside.recent);
    assert(v.exists("top/v6/results/k/record"));

    v.startCrashLog();
    assert(setAside(top.value, 6, "o", 3, () => true, aside) == SetAside.setAside);
    assert(aside == ".collecting-v6-o-3" && !v.exists("top/v6"));
    // The aside is durable: a crash now never brings `v6` back.
    bool keepNone(size_t) @safe nothrow @nogc => false;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(!image.exists("top/v6") && image.exists("top/.collecting-v6-o-3"));
    // Its lock is free again, and the lock file stays.
    LayoutLock!MemDir again;
    assert(LayoutLock!MemDir.take(top.value, 6, true, again, e), e.context);
    assert(again.close() == IoError.init);

    assert(deleteAside(top.value, aside));
    assert(!v.exists("top/" ~ aside) && v.exists("top/v6.lock"));
    assert(!deleteAside(top.value, "v6.lock"));
}

/// ST28: an opener that arrives while a collection holds the lock cannot
/// take its shared lock, so it never opens the layout the collection is
/// setting aside; once the collection is done it opens a fresh one.
@("store.layout.ST28.openerWaitsForTheCollection")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("top/v6");
    v.writeFile("top/v6.lock", null);
    auto top = openRoot!(Rights.all)(v, "top", ambientAuthority());
    LayoutLock!MemDir opener;
    IoError e;
    bool tried;
    void arrive(SetAsideStep s) @safe
    {
        if (s != SetAsideStep.locked)
            return;
        tried = true;
        // MemVfs fails a lock it would wait for, where a kernel would block.
        assert(!LayoutLock!MemDir.take(top.value, 6, true, opener, e));
        assert(e.kind == ErrorKind.wouldBlock);
    }
    string aside;
    assert(setAside(top.value, 6, "o", 0, () => true, aside, &arrive) == SetAside.setAside);
    assert(tried);
    assert(LayoutLock!MemDir.take(top.value, 6, true, opener, e), e.context);
    auto fresh = top.value.walkAll("v6");
    assert(!fresh.hasError && v.exists("top/v6") && v.exists("top/" ~ aside));
    assert(opener.close() == IoError.init);
}

/// ST28: an aside is deleted only after the top directory is flushed: a
/// crash during the deletion leaves the aside, never a half-deleted `v<N>`.
@("store.layout.ST28.deleteFlushesFirst")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("top/v6");
    v.writeFile("top/v6/a", cast(const(ubyte)[]) "a");
    v.writeFile("top/v6.lock", null);
    auto top = openRoot!(Rights.all)(v, "top", ambientAuthority());
    // Set aside by hand, unflushed, as a collector that crashed before its
    // flush leaves it.
    v.startCrashLog();
    assert(!top.value.renameNoReplaceAt("v6", top.value, ".collecting-v6-o-0").hasError);
    assert(deleteAside(top.value, ".collecting-v6-o-0"));
    // Whatever the crash keeps of the deletion, `v6` is gone for good.
    bool keepNone(size_t) @safe nothrow @nogc => false;
    auto image = testVfs();
    assert(v.buildCrashImage(*image, &keepNone));
    assert(!image.exists("top/v6"));
}

/// ST36: a layout lock inherited by a forked child is abandoned there, so
/// the parent keeps its lock.
@("store.layout.ST36.forkedChildKeepsTheLock")
@safe unittest
{
    auto v = testVfs();
    v.mkdirs("top");
    auto top = openRoot!(Rights.all)(v, "top", ambientAuthority());
    const parent = v.newProcess();
    v.process = parent;
    testIdentity = ForkIdentity(1, 1, 1);
    LayoutLock!MemDir l;
    IoError e;
    assert(LayoutLock!MemDir.take(top.value, 7, true, l, e, &readTestIdentity), e.context);
    v.writeFile("top/v7/x", null);
    const child = v.fork(parent);
    v.process = child;
    testIdentity = ForkIdentity(1, 2, 2);
    assert(!l.usable && l.close() == IoError.init);
    v.process = 0;
    string aside;
    assert(setAside(top.value, 7, "o", 0, () => true, aside) == SetAside.inUse);
    v.exit(child);
    v.exit(parent);
    testIdentity = ForkIdentity(1, 1, 1);
}
