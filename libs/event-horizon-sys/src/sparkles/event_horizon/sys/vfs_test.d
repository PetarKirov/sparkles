/**
Native tests of `BlockingVfs` (testing.md oracles 1, 3, 4 and 6).

Trees are built with plain POSIX calls in a fresh temporary directory, never
through the backend under test. The attack table runs twice: once with the
platform's kernel resolver where it applies, once forced onto the component
walk (oracle 3); both answer to the same hand-derived expectations, so they
agree with each other.
*/
module sparkles.event_horizon.sys.vfs_test;

version (unittest):
version (Posix):

import std.conv : to;
import std.file : exists, mkdirRecurse, read, readLink, rmdirRecurse, symlink, tempDir, write;
import std.path : buildPath, dirName;
import std.string : indexOf, toStringz;

import sparkles.base.vfs;
import sparkles.base.vfs.testing : runAttackTable;
import sparkles.event_horizon.sys.testing : NativeFixture, differentialLog,
    differentialMemVfs, scratchDir;
import sparkles.event_horizon.sys.vfs;

/// The attack-table fixture over this backend.
alias Fixture = NativeFixture!BlockingVfs;

private void expectNoFailures(string[] failures, string what) @safe
{
    if (failures.length)
    {
        import std.array : join;

        assert(0, what ~ ":\n" ~ failures.join("\n"));
    }
}

@("vfs.blocking.oracle1.defaultResolver")
@safe unittest
{
    size_t skipped;
    auto failures = runAttackTable!Fixture(() => Fixture.make(), skipped);
    expectNoFailures(failures, "attack table, default resolver");
    assert(skipped == 2 * 8, "only the two mount rows are skipped");
}

@("vfs.blocking.oracle3.componentWalk")
@safe unittest
{
    // The same rows forced onto the component walk: with oracle 1 above, both
    // resolvers meet the same expectations, so they agree (VFR1).
    size_t skipped;
    auto failures = runAttackTable!Fixture(() => Fixture.make(), skipped,
        (BlockingVfs* v) { v.forceComponentWalk = true; });
    expectNoFailures(failures, "attack table, component walk");
}

@("vfs.blocking.VFR2.reportsTheKernelResolver")
@safe unittest
{
    auto v = new BlockingVfs;
    auto dir = scratchDir("vfr2");
    ResolvePolicy strict, macCovered;
    macCovered.crossMounts = true;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority(), strict);
    auto crossing = openRoot!(Rights.all)(v, dir, ambientAuthority(), macCovered);
    version (linux)
    {
        assert(root.value.resolution == Resolution.kernelWholePath);
        assert(root.value.mountCheck == MountCheck.kernel);
    }
    else version (OSX)
    {
        assert(root.value.resolution == Resolution.componentWalk, "O_NOFOLLOW_ANY needs crossMounts");
        assert(crossing.value.resolution == Resolution.kernelWholePath);
        assert(root.value.mountCheck == MountCheck.racy);
    }
    rmdirRecurse(dir);
}

@("vfs.blocking.VFP8.realMountPoint")
@safe unittest
{
    // A mount point every system has: /proc on Linux, /dev on macOS.
    version (linux)
        enum mounted = "proc";
    else version (OSX)
        enum mounted = "dev";
    else
        enum mounted = "";
    static if (mounted.length)
    {
        auto v = new BlockingVfs;
        ResolvePolicy refuse, allow;
        allow.crossMounts = true;
        foreach (force; [false, true])
        {
            v.forceComponentWalk = force;
            auto strict = openRoot!(Rights.readOnly)(v, "/", ambientAuthority(), refuse);
            assert(strict.value.walk(mounted).error.kind == ErrorKind.crossesMount);
            auto open = openRoot!(Rights.readOnly)(v, "/", ambientAuthority(), allow);
            assert(!open.value.walk(mounted).hasError);
        }
    }
}

@("vfs.blocking.VFN14.searchOnlyDirectory")
@system unittest
{
    import core.sys.posix.sys.stat : chmod;

    auto dir = scratchDir("search");
    mkdirRecurse(buildPath(dir, "s", "c"));
    chmod(buildPath(dir, "s").toStringz, octal111);
    scope (exit)
    {
        chmod(buildPath(dir, "s").toStringz, octal755);
        rmdirRecurse(dir);
    }
    auto v = new BlockingVfs;
    foreach (force; [false, true])
    {
        v.forceComponentWalk = force;
        auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
        auto c = root.value.walk("s/c");
        assert(!c.hasError, "walk through a search-only directory, forced walk: " ~ force.to!string
            ~ ": " ~ (c.hasError ? c.error.kind.to!string : ""));
    }
}

private enum uint octal111 = 73, octal755 = 493, octal777 = 511, octal666 = 438,
    octal600 = 384, octal700 = 448;

@("vfs.blocking.VFN12.sharingModeBits")
@system unittest
{
    import core.sys.posix.sys.stat : umask;

    const mask = umask(octal777 & ~octal755); // read the umask...
    umask(mask);                              // ...and put it back
    auto dir = scratchDir("sharing");
    scope (exit) rmdirRecurse(dir);
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    assert(!root.value.mkdirAt("shared").hasError);
    assert(!root.value.mkdirAt("own", OwnerOnly()).hasError);
    assert(!root.value.openFile!(OpenMode.createNew)("f", OwnerOnly()).hasError);
    assert(!root.value.mkdirAt("bits", PosixMode(octal700 | 8)).hasError);
    assert(root.value.statAt("shared").value.permissions == (octal777 & ~mask));
    assert(root.value.statAt("own").value.permissions == (octal700 & ~mask));
    assert(root.value.statAt("f").value.permissions == (octal600 & ~mask));
    assert(root.value.statAt("bits").value.permissions == ((octal700 | 8) & ~mask));
}

@("vfs.blocking.VFH8.closeOnExec")
@system unittest
{
    import core.sys.posix.fcntl : fcntl, F_GETFD, FD_CLOEXEC;

    auto dir = scratchDir("cloexec");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "x");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    auto file = root.value.openFile!(OpenMode.read)("f");
    auto sub = root.value.walk("");
    foreach (h; [root.value.backendHandle, sub.value.backendHandle])
    {
        const fd = *cast(const(int)*)&h;
        assert(fcntl(fd, F_GETFD) & FD_CLOEXEC);
    }
}

/// A file lends the descriptor it holds, so the loop's verbs can use it; a
/// backend without descriptors offers no borrow at all.
@("vfs.blocking.borrowFd")
@system unittest
{
    import core.sys.posix.unistd : read;
    import sparkles.base.vfs.mem : MemVfs;
    import sparkles.event_horizon.sys.descriptor : isFdBorrowable;

    auto dir = scratchDir("borrow");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "lent");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    auto file = root.value.openFile!(OpenMode.read)("f");
    static assert(isFdBorrowable!(typeof(file.value)));

    char[8] buf;
    const n = read(file.value.borrowFd().fd, buf.ptr, buf.length);
    assert(buf[0 .. n] == "lent");

    alias MemFile = typeof(openRoot!(Rights.all)(new MemVfs, "", ambientAuthority())
        .value.openFile!(OpenMode.read)("f").value);
    static assert(!isFdBorrowable!MemFile);
}

@("vfs.blocking.VFN2.classification")
@safe unittest
{
    auto dir = scratchDir("classify");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "x");
    symlink("f", buildPath(dir, "l"));
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    assert(root.value.openDir("f").error.kind == ErrorKind.notADirectory);
    assert(root.value.openDir("l").error.kind == ErrorKind.symlinkRefused);
    assert(root.value.openFile!(OpenMode.read)("l").error.kind == ErrorKind.symlinkRefused);
    assert(root.value.statAt("l").value.kind == EntryKind.symlink);
    assert(root.value.unlinkAt("missing").error.kind == ErrorKind.notFound);
    assert(!root.value.mkdirAt("d").hasError);
    assert(root.value.unlinkAt("d").error.kind == ErrorKind.isADirectory);
    assert(root.value.openFile!(OpenMode.read)("d").error.kind == ErrorKind.isADirectory);
}

@("vfs.blocking.VFR5.withdrawal")
@safe unittest
{
    version (linux) {} else version (OSX) {} else return;
    auto dir = scratchDir("withdraw");
    scope (exit) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "a"));
    auto v = new BlockingVfs;
    ResolvePolicy p;
    version (OSX)
        p.crossMounts = true;
    auto required = openRoot!(Rights.all)(v, dir, ambientAuthority(), p, CreateDefault.shared_, true);
    auto ordinary = openRoot!(Rights.all)(v, dir, ambientAuthority(), p);
    assert(ordinary.value.resolution == Resolution.kernelWholePath);
    v.simulateWithdrawal = true;
    assert(ordinary.value.resolution == Resolution.componentWalk, "the change is reported");
    assert(!ordinary.value.walk("a").hasError, "an ordinary root uses the component walk");
    assert(required.value.walk("a").error.kind == ErrorKind.unsupported,
        "a root that requires the kernel resolver fails");
}

/// A reported race is retried up to the limit, and then fails (VFN4, VFR6).
version (linux)
@("vfs.blocking.VFN4.raceRetries")
@safe unittest
{
    auto dir = scratchDir("races");
    scope (exit) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "a"));
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    assert(root.value.resolution == Resolution.kernelWholePath);
    scope (exit) BlockingVfs.injectedRaces() = 0;

    BlockingVfs.injectedRaces() = raceRetries;
    assert(!root.value.walk("a").hasError, "the last permitted attempt still runs");
    assert(BlockingVfs.injectedRaces() == 0);

    BlockingVfs.injectedRaces() = raceRetries + 1;
    const exhausted = root.value.walk("a");
    assert(exhausted.error.kind == ErrorKind.raceRetryExhausted);
    assert(BlockingVfs.injectedRaces() == 0, "no attempt beyond the limit");
}

/// An interruption is retried without counting as a race (VFN4).
version (linux)
@("vfs.blocking.VFN4.interruptionIsNotARace")
@system unittest
{
    import core.stdc.errno : EAGAIN, EINTR;
    import core.sys.posix.fcntl : AT_FDCWD, O_DIRECTORY, O_RDONLY, open;
    import sparkles.base.vfs.types : maxSplicedPathLength;

    BlockingVfs v;
    char[maxSplicedPathLength + 1] z;
    z[0 .. 2] = ".\0";
    const policy = ResolvePolicy.init;
    const how = BlockingVfs.resolveHow(policy);
    const start = BlockingVfs.Handle(AT_FDCWD);

    uint calls;
    auto interrupted = v.retryRaces(() => ++calls <= raceRetries + 5 ? -EINTR
        : open("/", O_RDONLY | O_DIRECTORY), start, z, how, policy);
    assert(!interrupted.hasError, "interruptions never exhaust the race budget");
    assert(calls == raceRetries + 6);
    v.close(interrupted.value);

    calls = 0;
    auto raced = v.retryRaces(() { ++calls; return -EAGAIN; }, start, z, how, policy);
    assert(raced.error.kind == ErrorKind.raceRetryExhausted);
    assert(calls == raceRetries + 1, "exactly the permitted attempts");
}

@("vfs.blocking.oracle4.differential")
@safe unittest
{
    // One scenario on both backends; every result and the final tree match.
    auto mem = differentialMemVfs();
    mem.mkdirs("r");
    auto memRoot = openRoot!(Rights.all)(mem, "r", ambientAuthority());
    const memLog = differentialLog(memRoot.value);

    auto dir = scratchDir("diff");
    scope (exit) rmdirRecurse(dir);
    auto v = new BlockingVfs;
    auto nativeRoot = openRoot!(Rights.all)(v, dir, ambientAuthority());
    const nativeLog = differentialLog(nativeRoot.value);
    assert(memLog == nativeLog, "\nMemVfs:      " ~ memLog ~ "\nBlockingVfs: " ~ nativeLog);
}

version (linux)
{
    import sparkles.event_horizon.sys.posix : Statx;

    // glibc's wrapper (2.28+); druntime does not declare it.
    extern (C) int statx(int dirfd, const(char)* path, int flags, uint mask, Statx* buf)
        nothrow @nogc;
}

/// `statx` and `fstatat` give the same `Stat`, device number included, so the
/// ring's statx path and the blocking path compare equal (VFB5).
version (linux)
@("vfs.blocking.statxMatchesFstatat")
@system unittest
{
    import core.sys.posix.fcntl : AT_FDCWD, AT_SYMLINK_NOFOLLOW;
    import core.sys.posix.sys.stat : fstatat, stat_t;
    import sparkles.event_horizon.sys.posix : STATX_BASIC_STATS, Statx;
    import sparkles.event_horizon.sys.vfs : statxToStat, toStat;

    auto dir = scratchDir("statx");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "twelve bytes");
    mkdirRecurse(buildPath(dir, "d"));
    symlink("f", buildPath(dir, "l"));
    // /proc sits on a different device from the scratch directory.
    foreach (path; [buildPath(dir, "f"), buildPath(dir, "d"), buildPath(dir, "l"), "/proc/self"])
    {
        stat_t st;
        Statx sx;
        assert(fstatat(AT_FDCWD, path.toStringz, &st, AT_SYMLINK_NOFOLLOW) == 0);
        assert(statx(AT_FDCWD, path.toStringz, AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS, &sx) == 0);
        foreach (mask; [StatMask.basic, StatMask.mtime, StatMask.identity, StatMask.change,
                cast(StatMask)(StatMask.mtime | StatMask.identity | StatMask.change)])
            assert(statxToStat(sx, mask) == toStat(st, mask), path);
    }
}

/// A field `statx` did not fill (its `stx_mask` bit clear) is absent from
/// the `Stat`, never a present zero a fingerprint would trust (FSC3).
version (linux)
@("vfs.blocking.statxMaskIsHonoured")
@safe pure nothrow @nogc unittest
{
    import sparkles.event_horizon.sys.posix : STATX_BASIC_STATS, STATX_CTIME, STATX_INO, STATX_MTIME, Statx;
    import sparkles.event_horizon.sys.vfs : statxToStat;

    enum all = cast(StatMask)(StatMask.mtime | StatMask.identity | StatMask.change);
    Statx sx;
    sx.stx_mode = 0x8000 | 420; // S_IFREG, 0644
    sx.stx_ino = 7;
    sx.stx_mtime.tv_sec = 1;
    sx.stx_ctime.tv_sec = 2;
    sx.stx_mask = STATX_BASIC_STATS;
    const full = statxToStat(sx, all);
    assert(full.hasMtime && full.hasIdentity && full.hasCtime && full.inode == 7);

    sx.stx_mask = STATX_BASIC_STATS & ~(STATX_CTIME | STATX_INO);
    const partial = statxToStat(sx, all);
    assert(partial.hasMtime && !partial.hasIdentity && !partial.hasCtime);
    sx.stx_mask = STATX_BASIC_STATS & ~STATX_MTIME;
    assert(!statxToStat(sx, all).hasMtime);
}

/// VFO6: a directory reached through a followed link has the identity of the
/// directory itself, and a sibling's differs.
@("vfs.blocking.VFO6.identity")
@system unittest
{
    auto dir = scratchDir("identity");
    scope (exit) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "a/inner"));
    mkdirRecurse(buildPath(dir, "b"));
    symlink(".", buildPath(dir, "a/self"));
    auto v = new BlockingVfs;
    ResolvePolicy follow;
    follow.symlinks = SymlinkPolicy.beneath;
    auto root = openRoot!(Rights.readOnly)(v, dir, ambientAuthority(), follow);
    auto a = root.value.walk("a");
    auto self = a.value.walk("self");
    const own = a.value.stat(StatMask.identity).value;
    const linked = self.value.stat(StatMask.identity).value;
    assert(own.hasIdentity && linked.hasIdentity);
    assert(own.device == linked.device && own.inode == linked.inode);
    assert(own.inode != root.value.statAt("b", StatMask.identity).value.inode);
    assert(!a.value.stat().value.hasIdentity);
}

/// VFO6: a rewrite moves the change time even when the size and the
/// modification time are put back, as `touch -r` puts them back.
@("vfs.blocking.VFO6.change")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.datetime.systime : SysTime;
    import std.file : getTimes, setTimes;

    auto dir = scratchDir("change");
    scope (exit) rmdirRecurse(dir);
    const path = buildPath(dir, "f");
    write(path, "same size");
    SysTime accessed, modified;
    getTimes(path, accessed, modified);
    // Whole seconds, which `setTimes` puts back exactly.
    modified = SysTime.fromUnixTime(modified.toUnixTime);
    setTimes(path, accessed, modified);
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.readOnly)(v, dir, ambientAuthority());
    const mask = cast(StatMask)(StatMask.mtime | StatMask.change);
    const before = root.value.statAt("f", mask).value;
    assert(before.hasCtime && before.ctimeNs > 0);
    assert(!root.value.statAt("f").value.hasCtime);

    // A coarse clock can put the rewrite in the same tick; try until it moves.
    Stat after;
    foreach (attempt; 0 .. 200)
    {
        Thread.sleep(10.msecs);
        write(path, "same SIZE");
        setTimes(path, accessed, modified);
        after = root.value.statAt("f", mask).value;
        if (after.ctimeNs != before.ctimeNs)
            break;
    }
    assert(after.size == before.size && after.mtimeNs == before.mtimeNs);
    assert(after.ctimeNs > before.ctimeNs, "the change time cannot be put back");
}

/// VFO6: a hard link names the same file, so both names report one identity,
/// and making it moves the file's change time (its link count changed).
@("vfs.blocking.VFO6.hardLink")
@system unittest
{
    import core.sys.posix.unistd : link, unlink;
    import core.thread : Thread;
    import core.time : msecs;

    auto dir = scratchDir("hardlink");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "linked");
    write(buildPath(dir, "other"), "linked");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.readOnly)(v, dir, ambientAuthority());
    const mask = cast(StatMask)(StatMask.identity | StatMask.change);
    const before = root.value.statAt("f", mask).value;
    // A coarse clock (whole seconds on some filesystems) can put the link in
    // the same tick; link again until the change time moves.
    Stat f;
    foreach (attempt; 0 .. 200)
    {
        Thread.sleep(10.msecs);
        assert(link(buildPath(dir, "f").toStringz, buildPath(dir, "g").toStringz) == 0);
        f = root.value.statAt("f", mask).value;
        if (f.ctimeNs != before.ctimeNs || attempt == 199)
            break;
        assert(unlink(buildPath(dir, "g").toStringz) == 0);
    }
    const g = root.value.statAt("g", mask).value;
    const other = root.value.statAt("other", mask).value;
    assert(f.hasIdentity && g.hasIdentity && f.device == g.device && f.inode == g.inode);
    assert(other.inode != f.inode, "equal content is not one identity");
    assert(f.ctimeNs == g.ctimeNs && f.ctimeNs > before.ctimeNs, "the link changed the file");
}

@("vfs.blocking.VFB7.mapping")
@system unittest
{
    static assert(hasMap!BlockingVfs);
    auto dir = scratchDir("map");
    scope (exit)
        rmdirRecurse(dir);
    auto big = new ubyte[1 << 20];
    foreach (i, ref b; big)
        b = cast(ubyte)(i * 7 + i / 4096);
    write(buildPath(dir, "big"), big);
    write(buildPath(dir, "empty"), "");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.readOnly)(v, dir, ambientAuthority());
    auto file = root.value.openFile!(OpenMode.read)("big");
    auto mapped = file.value.map();
    assert(!mapped.hasError);
    file.value.close();
    assert(mapped.value.bytes == big, "the mapping equals the file, and outlives its handle");
    auto empty = root.value.openFile!(OpenMode.read)("empty");
    assert(empty.value.map().value.bytes.length == 0);
}

@("vfs.blocking.VFB8.optionalPrimitives")
@system unittest
{
    static assert(hasRenameNoReplace!BlockingVfs && hasLinkAt!BlockingVfs
        && hasSetPermissions!BlockingVfs);
    auto dir = scratchDir("vfb8");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "a"), "a");
    write(buildPath(dir, "b"), "b");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    const h = root.value.backendHandle;
    const taken = v.renameNoReplaceAt(h, "a", h, "b");
    // A file system without the flag says unsupported; an atomic create then links.
    assert(taken.hasError);
    assert(taken.error.kind == ErrorKind.exists || taken.error.kind == ErrorKind.unsupported);
    assert(cast(string) read(buildPath(dir, "b")) == "b");
    if (taken.error.kind == ErrorKind.exists)
    {
        assert(!v.renameNoReplaceAt(h, "a", h, "c").hasError);
        assert(!exists(buildPath(dir, "a")) && cast(string) read(buildPath(dir, "c")) == "a");
    }
    assert(!v.linkAt(h, "b", h, "d").hasError && cast(string) read(buildPath(dir, "d")) == "b");
    assert(v.linkAt(h, "b", h, "d").error.kind == ErrorKind.exists);
}

@("vfs.blocking.VFB10.locksBelongToTheOpenFile")
@system unittest
{
    static assert(hasFileLock!BlockingVfs);
    auto dir = scratchDir("vfb10");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    const h = root.value.backendHandle;
    auto a = v.openFileAt(h, "f", OpenMode.read, Sharing.init);
    auto b = v.openFileAt(h, "f", OpenMode.read, Sharing.init);
    assert(!a.hasError && !b.hasError);

    // Two opens in one process are two open file descriptions: they conflict.
    assert(!v.lockFile(a.value, LockKind.shared_, false).hasError);
    assert(!v.lockFile(b.value, LockKind.shared_, false).hasError);
    assert(v.lockFile(b.value, LockKind.exclusive, false).error.kind == ErrorKind.wouldBlock);
    assert(!v.unlockFile(a.value).hasError);
    assert(!v.lockFile(b.value, LockKind.exclusive, false).hasError);
    assert(v.lockFile(a.value, LockKind.shared_, false).error.kind == ErrorKind.wouldBlock);

    // Closing the holder releases the lock.
    assert(!v.close(b.value).hasError);
    assert(!v.lockFile(a.value, LockKind.exclusive, true).hasError);
    assert(!v.close(a.value).hasError);
}

@("vfs.blocking.VFB11.fileSystemIdentity")
@system unittest
{
    import std.process : execute;
    import std.string : strip;

    static assert(hasFsInfo!BlockingVfs);
    auto dir = scratchDir("vfb11");
    scope (exit) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "sub"));
    write(buildPath(dir, "sub", "f"), "");
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    const h = root.value.backendHandle;
    auto sub = v.openDirAt(h, "sub");
    auto f = v.openFileAt(sub.value, "f", OpenMode.read, Sharing.init);
    scope (exit) { v.close(f.value); v.close(sub.value); }

    // The type agrees with the kernel's, as `stat -f` names it.
    const info = v.fsInfo(sub.value);
    assert(!info.hasError);
    const statName = execute(["stat", "-f", "-c", "%T", dir]);
    if (statName.status == 0)
    {
        static immutable string[FsType.max + 1] names = [
            FsType.ext4: "ext2/ext3", FsType.xfs: "xfs", FsType.btrfs: "btrfs",
            FsType.tmpfs: "tmpfs", FsType.overlay: "overlayfs", FsType.zfs: "zfs",
            FsType.f2fs: "f2fs", FsType.nfs: "nfs", FsType.fuse: "fuseblk",
        ];
        const expected = statName.output.strip;
        if (info.value.type != FsType.other && names[info.value.type].length)
            assert(names[info.value.type] == expected
                || (info.value.type == FsType.fuse && expected == "fuse"),
                "fsInfo says " ~ names[info.value.type] ~ ", stat says " ~ expected);
    }
    // A plain subdirectory and a file are not mount roots; `/` is one.
    assert(info.value.mountRootKnown && !info.value.mountRoot);
    const fi = v.fsInfo(f.value).value;
    assert(fi.mountRootKnown && !fi.mountRoot && fi.type == info.value.type);
    auto slash = openRoot!(Rights.readOnly)(v, "/", ambientAuthority());
    const si = v.fsInfo(slash.value.backendHandle).value;
    assert(si.mountRootKnown && si.mountRoot);
}

@("vfs.blocking.VFB11.linuxTypes")
@safe pure nothrow @nogc unittest
{
    version (linux)
    {
        assert(linuxFsType(0xEF53) == FsType.ext4);
        assert(linuxFsType(0x58465342) == FsType.xfs);
        assert(linuxFsType(0x9123683E) == FsType.btrfs);
        assert(linuxFsType(0x01021994) == FsType.tmpfs);
        assert(linuxFsType(0x794C7630) == FsType.overlay);
        assert(linuxFsType(0x65735546) == FsType.fuse);
        assert(linuxFsType(0x6969) == FsType.nfs);
        assert(linuxFsType(0x01021997) == FsType.ninep);
        assert(linuxFsType(0x6A656A63) == FsType.virtiofs);
        assert(linuxFsType(0x12345678) == FsType.other);
    }
}

/// Two competing creators produce exactly one complete winner, never a silent replacement.
@("vfs.blocking.VFO9.concurrentCreateHasOneWinner")
@system unittest
{
    import core.thread : Thread;

    auto dir = scratchDir("race");
    scope (exit) rmdirRecurse(dir);
    static immutable string[2] bytes = ["first complete document", "second complete document"];
    foreach (round; 0 .. 8)
    {
        const name = "race-" ~ round.to!string;
        bool[2] committed;
        Thread[2] threads;
        foreach (i; 0 .. 2)
        {
            // One backend and root per thread, as two processes would have.
            threads[i] = new Thread(((size_t me) => () {
                auto v = new BlockingVfs;
                auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
                committed[me] = !root.value.writeFileAtomic!(AtomicMode.createNew)(name,
                    bytes[me]).hasError;
            })(i));
        }
        foreach (t; threads)
            t.start();
        foreach (t; threads)
            t.join();
        assert(committed[0] != committed[1]);
        assert(cast(string) read(buildPath(dir, name)) == bytes[committed[0] ? 0 : 1]);
    }
}

@("vfs.blocking.VFO9.keepPermissionsIgnoresTheUmask")
@system unittest
{
    import core.sys.posix.sys.stat : chmod;
    import core.sys.posix.unistd : symlink;

    enum keep = AtomicMode(AtomicDisposition.replace, keepPermissions: true, syncDirectory: true);
    auto dir = scratchDir("keep");
    scope (exit) rmdirRecurse(dir);
    const path = buildPath(dir, "f");
    write(path, "original");
    assert(chmod(path.toStringz, octal666) == 0); // bits a common umask clears
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.all)(v, dir, ambientAuthority());
    const replaced = root.value.writeFileAtomic!keep("f", "replacement");
    assert(!replaced.hasError && replaced.value.directorySynced);
    assert(root.value.statAt("f").value.permissions == octal666);
    assert(cast(string) read(path) == "replacement");
    assert(symlink("f".toStringz, buildPath(dir, "l").toStringz) == 0);
    assert(root.value.writeFileAtomic!keep("l", "through").error.kind == ErrorKind.symlinkRefused);
    assert(cast(string) read(path) == "replacement");
}

@("vfs.blocking.VFO12.fifoIsRefusedWithoutWaiting")
@system unittest
{
    import core.sys.posix.sys.stat : mkfifo;
    import std.array : appender;

    auto dir = scratchDir("fifo");
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "f"), "\xef\xbb\xbfa\r\nb\n");
    assert(mkfifo(buildPath(dir, "pipe").toStringz, octal600) == 0);
    auto v = new BlockingVfs;
    auto root = openRoot!(Rights.readOnly)(v, dir, ambientAuthority());
    auto sink = appender!(ubyte[]);
    assert(root.value.readFile("f", sink).value == 8);
    assert(sink[] == cast(const(ubyte)[]) "\xef\xbb\xbfa\r\nb\n");
    const fifo = root.value.readFile("pipe", sink);
    assert(fifo.hasError && fifo.error.context == "not a regular file");
    assert(root.value.readFile("f", sink, 2).error.kind == ErrorKind.bufferTooSmall);
}

@("vfs.blocking.VFB9.pathOf")
@system unittest
{
    static assert(hasPathOf!BlockingVfs);
    auto dir = scratchDir("pathof");
    scope (exit)
        rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "real", "p"));
    write(buildPath(dir, "real", "p", "q"), "x");
    symlink(buildPath(dir, "real"), buildPath(dir, "via"));
    mkdirRecurse(buildPath(dir, "out"));

    auto v = new BlockingVfs;
    // Opened through a link: the path reported is where the directory is.
    auto store = openRoot!(Rights.readOnly)(v, buildPath(dir, "via"), ambientAuthority());
    char[4096] buffer;
    auto n = v.pathOf(store.value.backendHandle, buffer[]);
    assert(!n.hasError);
    const real_ = buffer[0 .. n.value].idup;
    assert(real_.length > 5 && real_[0] == '/' && real_[$ - 5 .. $] == "/real", real_);

    char[4] small;
    assert(v.pathOf(store.value.backendHandle, small[]).error.kind == ErrorKind.nameTooLong);

    auto dest = openRoot!(Rights.all)(v, buildPath(dir, "out"), ambientAuthority());
    assert(!dest.value.symlinkTo("s", store.value, "p/q").hasError);
    assert(readLink(buildPath(dir, "out", "s")) == real_ ~ "/p/q",
        "the link names the real path, never the one the caller typed");
    assert(read(buildPath(dir, "out", "s")) == "x");
    assert(dest.value.symlinkTo("t", store.value, "../q").error.kind == ErrorKind.escapesRoot);
}

/// Store ST8: the real backend reports a file's link count, from `fstatat`
/// and from `statx` alike, so a hard-linked output can be refused.
@("vfs.linkCount")
@system unittest
{
    version (Posix)
    {
        import std.file : remove, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;
        import std.conv : text;
        import core.sys.posix.unistd : link;
        import std.string : toStringz;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : Rights;

        const dir = buildPath(tempDir, text("sparkles-vfs-links-", thisProcessID));
        import std.file : mkdirRecurse;

        mkdirRecurse(dir);
        scope (exit)
            rmdirRecurse(dir);
        write(buildPath(dir, "a"), "x");
        auto vfs = new BlockingVfs;
        auto r = openRoot!(Rights.all)(vfs, dir, ambientAuthority());
        assert(!r.hasError);
        auto one = r.value.statAt("a");
        assert(one.value.hasLinks && one.value.links == 1);
        assert(link(buildPath(dir, "a").toStringz, buildPath(dir, "b").toStringz) == 0);
        auto two = r.value.statAt("a");
        assert(two.value.hasLinks && two.value.links == 2);
    }
}

/// Store ST32: the real backend reports a tmpfs's `inode64` exactly when its
/// mount options in `/proc/self/mountinfo` say which (`inode64` or
/// `inode32`), and as unknown otherwise.
@("vfs.fsInfo.tmpfsInode64")
@system unittest
{
    version (linux)
    {
        import std.algorithm.iteration : splitter;
        import std.algorithm.searching : canFind, countUntil;
        import std.array : array;
        import std.conv : text;
        import std.file : exists, readText;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : FsType, Rights;
        import sparkles.test_runner.skip : skipTest;

        if (!exists("/dev/shm"))
            return skipTest("no /dev/shm");
        string[] options;
        bool tmpfs;
        foreach (line; readText("/proc/self/mountinfo").splitter('\n'))
        {
            auto fields = line.splitter(' ').array;
            if (fields.length < 5 || fields[4] != "/dev/shm")
                continue;
            const dash = fields.countUntil("-");
            if (dash < 0 || dash + 3 >= fields.length)
                continue;
            tmpfs = fields[dash + 1] == "tmpfs";
            options = fields[dash + 3].splitter(',').array;
        }
        if (!tmpfs)
            return skipTest("/dev/shm is no tmpfs here");
        auto vfs = new BlockingVfs;
        auto r = openRoot!(Rights.readOnly)(vfs, "/dev/shm", ambientAuthority());
        assert(!r.hasError);
        auto info = r.value.fsInfo();
        assert(!info.hasError && info.value.type == FsType.tmpfs);
        const named = options.canFind("inode64") || options.canFind("inode32");
        assert(info.value.inode64Basis.length, "no basis named");
        if (named)
        {
            assert(info.value.inode64Known, text(options));
            assert(info.value.inode64 == options.canFind("inode64"), text(options));
            return;
        }
        // Neither named: 32-bit inode numbers, which is the only case the
        // kernel hides both (codex review 20); no configuration file counts.
        assert(info.value.inode64Known && !info.value.inode64, info.value.inode64Basis);
    }
}

/// Store A3, ST32: on the real backend, a listing reports every entry that
/// was present throughout it, across the several reads a large directory
/// takes, while another thread creates and removes other entries in it.
@("vfs.A3.listingUnderChurn")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import std.conv : text;
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : Rights;

    const dir = buildPath(tempDir, text("sparkles-vfs-a3-", thisProcessID));
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    enum stable = 2000;
    foreach (i; 0 .. stable)
        write(buildPath(dir, text("stable-", i)), "");
    shared bool done;
    auto churn = new Thread({
        size_t n;
        while (!atomicLoad(done))
        {
            const p = buildPath(dir, text("churn-", n++ % 500));
            try
            {
                write(p, "");
                remove(p);
            }
            catch (Exception)
            {
            }
        }
    });
    churn.start();
    scope (exit)
    {
        atomicStore(done, true);
        churn.join();
    }
    auto vfs = new BlockingVfs;
    auto r = openRoot!(Rights.readOnly)(vfs, dir, ambientAuthority());
    assert(!r.hasError);
    foreach (pass; 0 .. 20)
    {
        size_t seen;
        auto listing = r.value.list();
        assert(!listing.hasError);
        while (true)
        {
            auto more = listing.value.next();
            assert(!more.hasError);
            if (!more.value)
                break;
            const name = listing.value.front.name;
            if (name.length > 7 && name[0 .. 7] == "stable-")
                ++seen;
        }
        assert(seen == stable, text("pass ", pass, ": ", seen, " of ", stable, " stable entries listed"));
    }
}
