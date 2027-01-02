/**
`BlockingVfs`: the capability VFS's blocking backend (VFB4), one blocking
system call per primitive, relative to the parent handle.

On POSIX the primitives are the `*at` family, never following the named entry
(VFN9). Directories a walk passes through are opened for search only where
the platform can (VFN14). Linux resolves whole paths with `openat2(2)` and
macOS with `O_NOFOLLOW_ANY` where the policy allows (VFN5); each probe's
absence is cached for the process, its presence never (VFN3), and a race the
kernel reports is retried up to the limit (VFN4).

Specified in `docs/specs/base/vfs/backends.md`.
*/
module sparkles.event_horizon.sys.vfs;

version (Posix):

// `Darwin` is not predefined (`OSX` and the others are), and a version set
// in another module does not reach this one: without these lines every
// `version (Darwin)` below, `F_FULLFSYNC`'s and `fsInfo`'s included, is
// left out of an Apple build.
version (OSX) version = Darwin;
else version (iOS) version = Darwin;
else version (TVOS) version = Darwin;
else version (WatchOS) version = Darwin;

import core.atomic : atomicLoad, atomicStore;
import core.sys.posix.sys.types : mode_t;
import core.stdc.errno : errno, EACCES, EAGAIN, EBUSY, EEXIST, EINTR, EINVAL, EISDIR, ELOOP,
    ENAMETOOLONG, ENOENT, ENOSYS, ENOTDIR, ENOTEMPTY, EPERM, EXDEV;

import sparkles.base.io.errors : ErrorKind, IoError, IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.base.vfs.types : Access, Disposition, EntryKind, FsInfo, FsType, LockKind, MountCheck, OpenMode,
    ResolvePolicy, Sharing, Stat, StatMask, SymlinkPolicy, DotDotPolicy, maxNameLength,
    maxSplicedPathLength, raceRetries;
import sparkles.event_horizon.sys.descriptor : BorrowedFd, OwnedFd;
import sparkles.event_horizon.sys.error_kinds : errnoKind;
import sparkles.event_horizon.sys.posix;

/// The context a backend gives when its kernel resolver turned out to be
/// withdrawn during a call (VFR5).
enum kernelWithdrawnContext = "the kernel resolver is no longer available";

/// The blocking backend over POSIX system calls.
struct BlockingVfs
{
    /// An open descriptor.
    struct Handle
    {
        private int fd = -1;
    }

    /// A listing: a `DIR` over a fresh descriptor for the directory (VFN10).
    struct Listing
    {
        private DIR* dir;
    }

    /// Test switch: resolve every walk with the component walk (oracle 3).
    bool forceComponentWalk;

    /// Test switch: this instance behaves as if a probe had found the kernel
    /// resolver withdrawn (VFR5). The real cache is process-wide (VFN3); the
    /// switch is per instance so parallel tests do not see it.
    bool simulateWithdrawal;

    @disable this(this);

    // ------------------------------------------------------------ primitives

    /// The ambient open behind `openRoot`: follows links (VFH7).
    IoResult!Handle openRootDir(scope const(char)[] path) @safe nothrow @nogc
    {
        char[maxSplicedPathLength + 1] z;
        if (!terminate(path, z))
            return ioErr!Handle(ErrorKind.nameTooLong, OpKind.resolve);
        const fd = (() @trusted => retry(() => openat(AT_FDCWD, z.ptr,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC)))();
        return fd < 0 ? ioErr!Handle(failure(OpKind.resolve)) : ioOk(Handle(fd));
    }

    /// Opens the directory `name` in `dir` without following it.
    IoResult!Handle openDirAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
        => openDirectory(dir, name, O_RDONLY | O_DIRECTORY);

    /// Opens the directory `name` in `dir` for search only (VFN14).
    IoResult!Handle openSearchAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
        => openDirectory(dir, name, searchOnlyFlag ? searchOnlyFlag : O_RDONLY | O_DIRECTORY);

    /// A new handle to the directory `dir` names, with full access.
    IoResult!Handle reopen(Handle dir) @safe nothrow @nogc
    {
        const fd = (() @trusted => retry(() => openat(dir.fd, ".".ptr,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC)))();
        return fd < 0 ? ioErr!Handle(failure(OpKind.openAt)) : ioOk(Handle(fd));
    }

    /// Opens or creates the file `name` in `dir` without following it.
    IoResult!Handle openFileAt(Handle dir, scope const(char)[] name, OpenMode mode,
        Sharing sharing) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!Handle(ErrorKind.nameTooLong, OpKind.openAt);
        int flags = O_NOFOLLOW | O_CLOEXEC;
        final switch (mode.access)
        {
            case Access.read: flags |= O_RDONLY; break;
            case Access.write: flags |= O_WRONLY; break;
            case Access.readWrite: flags |= O_RDWR; break;
            case Access.append: flags |= O_WRONLY | O_APPEND; break;
        }
        final switch (mode.disposition)
        {
            case Disposition.existing: break;
            case Disposition.createNew: flags |= O_CREAT | O_EXCL; break;
            case Disposition.createOrTruncate: flags |= O_CREAT | O_TRUNC; break;
        }
        // VFO12: a FIFO without a writer must not block the open; a regular
        // file ignores the flag.
        if (mode.regularOnly)
            flags |= O_NONBLOCK;
        const bits = sharing.modeBits(false, mode.executable);
        const fd = (() @trusted => retry(() => openat(dir.fd, z.ptr, flags, bits)))();
        if (fd < 0)
        {
            const e = errno;
            // VFN2: O_NOFOLLOW on a link fails with ELOOP (EMLINK on FreeBSD,
            // EFTYPE on NetBSD).
            if (e == ELOOP || isBsdNoFollowErrno(e))
                return ioErr!Handle(ErrorKind.symlinkRefused, OpKind.openAt, e);
            return ioErr!Handle(failure(OpKind.openAt, e));
        }
        // A read-only open of a directory succeeds on POSIX; a File is never one.
        stat_t st;
        const statted = (() @trusted => .fstat(fd, &st))() == 0;
        if (statted && (st.st_mode & S_IFMT) == S_IFDIR)
        {
            (() @trusted => .close(fd))();
            return ioErr!Handle(ErrorKind.isADirectory, OpKind.openAt, EISDIR);
        }
        if (mode.regularOnly && (!statted || (st.st_mode & S_IFMT) != S_IFREG))
        {
            (() @trusted => .close(fd))();
            return ioErr!Handle(ErrorKind.other, OpKind.openAt, 0, IoErrorStage.completion,
                "not a regular file");
        }
        return ioOk(Handle(fd));
    }

    /// Creates the directory `name` in `dir`.
    IoResult!void mkdirAt(Handle dir, scope const(char)[] name, Sharing sharing)
        @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.mkdirAt);
        const bits = sharing.modeBits(true, false);
        const r = (() @trusted => retry(() => mkdirat(dir.fd, z.ptr, cast(ushort) bits)))();
        return mkdirOutcome(r < 0 ? errno : 0);
    }

    /// Stats the entry `name` in `dir` itself.
    IoResult!Stat statAt(Handle dir, scope const(char)[] name, StatMask mask) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!Stat(ErrorKind.nameTooLong, OpKind.statAt);
        stat_t st;
        const r = (() @trusted => fstatat(dir.fd, z.ptr, &st, AT_SYMLINK_NOFOLLOW))();
        return r < 0 ? ioErr!Stat(failure(OpKind.statAt)) : ioOk(toStat(st, mask));
    }

    /// Lends the descriptor behind `h`; `File.borrowFd` forwards here.
    BorrowedFd borrowFd(Handle h) const @safe pure nothrow @nogc => BorrowedFd(h.fd);

    /// Hands the descriptor behind `h` to a new owner; `File.intoOwnedFd` and
    /// `Dir.intoOwnedFd` forward here.
    OwnedFd ownedFd(Handle h) const @safe nothrow @nogc => OwnedFd(h.fd);

    /// Stats an open handle.
    IoResult!Stat fstat(Handle h, StatMask mask) @safe nothrow @nogc
    {
        stat_t st;
        const r = (() @trusted => .fstat(h.fd, &st))();
        return r < 0 ? ioErr!Stat(failure(OpKind.statAt)) : ioOk(toStat(st, mask));
    }

    /// Reads the target of the link `name` in `dir` into `buffer`.
    IoResult!size_t readlinkAt(Handle dir, scope const(char)[] name, scope char[] buffer)
        @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!size_t(ErrorKind.nameTooLong, OpKind.readlinkAt);
        const n = (() @trusted => readlinkat(dir.fd, z.ptr, buffer.ptr, buffer.length))();
        if (n < 0)
        {
            const e = errno;
            if (e == EINVAL)
                return ioErr!size_t(ErrorKind.other, OpKind.readlinkAt, e,
                    IoErrorStage.completion, "not a symbolic link");
            return ioErr!size_t(failure(OpKind.readlinkAt, e));
        }
        // readlink truncates silently: a full buffer may have been too small.
        if (cast(size_t) n == buffer.length)
            return ioErr!size_t(ErrorKind.bufferTooSmall, OpKind.readlinkAt);
        return ioOk(cast(size_t) n);
    }

    version (linux)
    {
        /**
        The absolute path of the directory `dir` holds, as the kernel holds it
        (VFB9): the target of `/proc/self/fd/<fd>`, its links resolved.
        */
        IoResult!size_t pathOf(Handle dir, scope char[] buffer) @safe nothrow @nogc
        {
            import core.sys.posix.unistd : readlink;

            // `/proc/self/fd/` and the descriptor's digits, terminated.
            char[32] link = 0;
            enum prefix = "/proc/self/fd/";
            link[0 .. prefix.length] = prefix;
            char[12] digits;
            size_t k = digits.length;
            uint fd = cast(uint) dir.fd;
            do
            {
                digits[--k] = cast(char)('0' + fd % 10);
                fd /= 10;
            }
            while (fd);
            link[prefix.length .. prefix.length + (digits.length - k)] = digits[k .. $];
            const n = (() @trusted => readlink(link.ptr, buffer.ptr, buffer.length))();
            if (n < 0)
                return ioErr!size_t(failure(OpKind.statAt, errno));
            if (cast(size_t) n == buffer.length)
                return ioErr!size_t(ErrorKind.nameTooLong, OpKind.statAt);
            return ioOk(cast(size_t) n);
        }
    }
    else version (Darwin)
    {
        /**
        The absolute path of the directory `dir` holds, as the kernel holds it
        (VFB9): `fcntl` with `F_GETPATH`, on every Apple system.
        */
        IoResult!size_t pathOf(Handle dir, scope char[] buffer) @safe nothrow @nogc
        {
            import core.sys.posix.fcntl : fcntl;

            enum F_GETPATH = 50;
            char[1024] path = 0; // MAXPATHLEN, which F_GETPATH writes into
            if ((() @trusted => fcntl(dir.fd, F_GETPATH, path.ptr))() == -1)
                return ioErr!size_t(failure(OpKind.statAt, errno));
            size_t n;
            while (n < path.length && path[n])
                ++n;
            if (n > buffer.length)
                return ioErr!size_t(ErrorKind.nameTooLong, OpKind.statAt);
            buffer[0 .. n] = path[0 .. n];
            return ioOk(n);
        }
    }

    version (linux)
    {
        /**
        The file system `h` is on (VFB11): its type from `fstatfs`'s magic
        number, and whether `h` names a mount root from `statx`'s
        `STATX_ATTR_MOUNT_ROOT`, which a bind mount of the same file system
        sets too. A kernel before 5.8 does not report the attribute, and
        `mountRootKnown` is then false.
        */
        IoResult!FsInfo fsInfo(Handle h) @safe nothrow @nogc
        {
            FsInfo info;
            Statfs sf;
            if ((() @trusted => retry(() => fstatfs(h.fd, &sf)))() < 0)
                return ioErr!FsInfo(failure(OpKind.statAt));
            info.type = linuxFsType(sf.f_type);
            Statx sx;
            const r = (() @trusted => retry(() => statx(h.fd, "".ptr, AT_EMPTY_PATH,
                STATX_BASIC_STATS, &sx)))();
            if (r < 0)
                return ioErr!FsInfo(failure(OpKind.statAt));
            if (sx.stx_attributes_mask & STATX_ATTR_MOUNT_ROOT)
            {
                info.mountRootKnown = true;
                info.mountRoot = (sx.stx_attributes & STATX_ATTR_MOUNT_ROOT) != 0;
            }
            // A tmpfs's `inode64`, from its super block's options in
            // `/proc/self/mountinfo`, matched by device (store ST32). Linux
            // prints `inode64` whenever the mount uses 64-bit inode numbers,
            // whatever its build's default, and hides both options only for
            // a mount using 32-bit numbers where 64 is not the default
            // (`shmem_show_options`): naming neither is 32-bit. Only the
            // running mount's own options count; no configuration file
            // upgrades one (codex review 20).
            if (info.type == FsType.ext4)
            {
                // The family's one magic number: the mount's own type names
                // which (ST32 allows `ext4` only).
                bool listed, wide;
                cast(void) tmpfsInode64(sx.stx_dev_major, sx.stx_dev_minor, listed, wide, info.mountType,
                    info.mountTypeLength);
            }
            if (info.type == FsType.tmpfs)
            {
                bool listed;
                if (!tmpfsInode64(sx.stx_dev_major, sx.stx_dev_minor, listed, info.inode64, info.mountType,
                        info.mountTypeLength))
                    info.inode64Basis = "its mount cannot be found in /proc/self/mountinfo";
                else
                {
                    info.inode64Known = true;
                    info.inode64Basis = !listed ? "its options name neither inode64 nor inode32, which the kernel "
                        ~ "does only for a mount using 32-bit inode numbers"
                        : info.inode64 ? "mounted with inode64" : "mounted with inode32";
                }
            }
            return ioOk(info);
        }

        // Whether `/proc/self/mountinfo` lists the tmpfs on device
        // `major:minor`; `found` whether its super block's options name
        // `inode64` or `inode32`, `inode64` which. False when the file cannot
        // be read or names no such mount.
        private static bool tmpfsInode64(uint major, uint minor, out bool found, out bool inode64,
            ref char[16] mountType, out ubyte mountTypeLength) @trusted nothrow @nogc
        {
            import core.sys.posix.fcntl : O_CLOEXEC, O_RDONLY, open;
            import core.sys.posix.unistd : close, read;

            const fd = open("/proc/self/mountinfo", O_RDONLY | O_CLOEXEC);
            if (fd < 0)
                return false;
            scope (exit)
                close(fd);
            char[8192] chunk;
            char[4096] line;
            size_t used;
            bool overlong;
            // One line: `id parent major:minor root point options [optional…] - type source superoptions`.
            bool judge(scope const(char)[] l)
            {
                size_t at, field;
                const(char)[] next()
                {
                    while (at < l.length && l[at] == ' ')
                        ++at;
                    const start = at;
                    while (at < l.length && l[at] != ' ')
                        ++at;
                    return l[start .. at];
                }
                cast(void) next();
                cast(void) next();
                const dev = next();
                char[24] want;
                size_t w;
                void put(uint n)
                {
                    char[10] d;
                    size_t k;
                    do
                        d[k++] = cast(char)('0' + n % 10);
                    while ((n /= 10) != 0);
                    while (k)
                        want[w++] = d[--k];
                }
                put(major);
                want[w++] = ':';
                put(minor);
                if (dev != want[0 .. w])
                    return false;
                // Past the optional fields, to ` - `.
                for (auto f = next(); f.length; f = next())
                    if (f == "-")
                    {
                        const type = next();
                        cast(void) next(); // the source
                        const options = next();
                        // The mount's own type, as mounted (`ext2`, `ext3`,
                        // `ext4` share one magic number; codex review 20).
                        mountTypeLength = cast(ubyte)(type.length < mountType.length ? type.length : 0);
                        mountType[0 .. mountTypeLength] = type[0 .. mountTypeLength];
                        if (type != "tmpfs")
                            return true;
                        size_t s;
                        foreach (i; 0 .. options.length + 1)
                            if (i == options.length || options[i] == ',')
                            {
                                if (options[s .. i] == "inode64")
                                    found = inode64 = true;
                                else if (options[s .. i] == "inode32")
                                    found = true;
                                s = i + 1;
                            }
                        return true;
                    }
                return false;
            }
            while (true)
            {
                const n = read(fd, chunk.ptr, chunk.length);
                if (n < 0)
                    return false;
                if (n == 0)
                    break;
                foreach (c; chunk[0 .. n])
                {
                    if (c == '\n')
                    {
                        if (!overlong && judge(line[0 .. used]))
                            return true;
                        used = 0;
                        overlong = false;
                    }
                    else if (used < line.length)
                        line[used++] = c;
                    else
                        overlong = true;
                }
            }
            return false;
        }
    }
    else version (Darwin)
    {
        /**
        The file system `h` is on (VFB11): its type from `fstatfs`'s
        `f_fstypename`, and whether `h` names a mount root, by comparing the
        path the kernel holds for it (`F_GETPATH`) with the mount's
        `f_mntonname`.
        */
        IoResult!FsInfo fsInfo(Handle h) @safe nothrow @nogc
        {
            FsInfo info;
            Statfs sf;
            if ((() @trusted => retry(() => fstatfs(h.fd, &sf)))() < 0)
                return ioErr!FsInfo(failure(OpKind.statAt));
            info.type = darwinFsType(cStringOf(sf.f_fstypename[]));
            char[1024] path;
            const n = pathOf(h, path[]);
            if (n.hasError)
                return ioErr!FsInfo(n);
            info.mountRootKnown = true;
            info.mountRoot = path[0 .. n.value] == cStringOf(sf.f_mntonname[]);
            return ioOk(info);
        }
    }

    /// Creates the link `name` in `dir` with `target` stored verbatim.
    IoResult!void symlinkAt(Handle dir, scope const(char)[] name, scope const(char)[] target)
        @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        char[maxSplicedPathLength + 1] t;
        if (!terminate(name, z) || !terminate(target, t))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.symlinkAt);
        const r = (() @trusted => symlinkat(t.ptr, dir.fd, z.ptr))();
        return symlinkOutcome(r < 0 ? errno : 0);
    }

    /// Removes the non-directory `name` in `dir`.
    IoResult!void unlinkAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.unlinkAt);
        const r = (() @trusted => unlinkat(dir.fd, z.ptr, 0))();
        return unlinkOutcome(dir, z, r < 0 ? errno : 0);
    }

    /// Removes the empty directory `name` in `dir`.
    IoResult!void rmdirAt(Handle dir, scope const(char)[] name) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.rmdirAt);
        const r = (() @trusted => unlinkat(dir.fd, z.ptr, AT_REMOVEDIR))();
        return rmdirOutcome(r < 0 ? errno : 0);
    }

    /// Renames `name` in `dir` to `dstName` in `dstDir`.
    IoResult!void renameAt(Handle dir, scope const(char)[] name, Handle dstDir,
        scope const(char)[] dstName) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z, d;
        if (!terminate(name, z) || !terminate(dstName, d))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.renameAt);
        const r = (() @trusted => renameat(dir.fd, z.ptr, dstDir.fd, d.ptr))();
        return renameOutcome(r < 0 ? errno : 0);
    }

    /// Renames `name` in `dir` to `dstName` in `dstDir` unless `dstName`
    /// exists (VFB8): `renameat2` with `RENAME_NOREPLACE` on Linux,
    /// `renameatx_np` with `RENAME_EXCL` on Darwin, `unsupported` elsewhere
    /// and on a file system without the flag.
    IoResult!void renameNoReplaceAt(Handle dir, scope const(char)[] name, Handle dstDir,
        scope const(char)[] dstName) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z, d;
        if (!terminate(name, z) || !terminate(dstName, d))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.renameAt);
        const r = (() @trusted => retry(() => renameNoReplace(dir.fd, z.ptr, dstDir.fd, d.ptr)))();
        return renameNoReplaceOutcome(r < 0 ? errno : 0);
    }

    /// Links `dstName` in `dstDir` to the entry `name` in `dir`, without
    /// following it (VFB8).
    IoResult!void linkAt(Handle dir, scope const(char)[] name, Handle dstDir,
        scope const(char)[] dstName) @safe nothrow @nogc
    {
        char[maxNameLength + 1] z, d;
        if (!terminate(name, z) || !terminate(dstName, d))
            return ioErr!void(ErrorKind.nameTooLong, OpKind.linkAt);
        const r = (() @trusted => retry(() => linkat(dir.fd, z.ptr, dstDir.fd, d.ptr, 0)))();
        return r < 0 ? ioErr!void(failure(OpKind.linkAt)) : ioOk();
    }

    /// Takes a `kind` lock on the open file `h` with `flock` (VFB10): owned by
    /// the open file description, so a second open of the file conflicts,
    /// and dropped when the last descriptor of it closes.
    IoResult!void lockFile(Handle h, LockKind kind, bool wait) @safe nothrow @nogc
    {
        const op = (kind == LockKind.exclusive ? LOCK_EX : LOCK_SH) | (wait ? 0 : LOCK_NB);
        const r = (() @trusted => retry(() => flock(h.fd, op)))();
        return r < 0 ? ioErr!void(failure(OpKind.lockFile)) : ioOk();
    }

    /// Drops the lock the open file `h` holds (VFB10).
    IoResult!void unlockFile(Handle h) @safe nothrow @nogc
    {
        const r = (() @trusted => retry(() => flock(h.fd, LOCK_UN)))();
        return r < 0 ? ioErr!void(failure(OpKind.lockFile)) : ioOk();
    }

    /// Sets an open file's permission bits exactly, regardless of the umask (VFB8).
    IoResult!void setPermissions(Handle h, uint bits) @safe nothrow @nogc
    {
        const r = (() @trusted => retry(() => fchmod(h.fd, cast(mode_t)(bits & octal7777))))();
        return r < 0 ? ioErr!void(failure(OpKind.setPermissions)) : ioOk();
    }

    // The errno classification of each mutation, shared with `RingVfs`, which
    // submits the same calls to the ring: the same errno, the same result.
    // `e` is 0 for success.
package(sparkles.event_horizon):

    IoResult!void mkdirOutcome(int e) const @safe nothrow @nogc
        => e == 0 ? ioOk() : ioErr!void(failure(OpKind.mkdirAt, e));

    IoResult!void symlinkOutcome(int e) const @safe nothrow @nogc
        => e == 0 ? ioOk() : ioErr!void(failure(OpKind.symlinkAt, e));

    IoResult!void unlinkOutcome(Handle dir, scope ref const char[maxNameLength + 1] z, int e)
        @safe nothrow @nogc
    {
        if (e == 0)
            return ioOk();
        // Linux says EISDIR for a directory; macOS says EPERM.
        if (e == EISDIR || (e == EPERM && isDirectoryAt(dir, z)))
            return ioErr!void(ErrorKind.isADirectory, OpKind.unlinkAt, e);
        return ioErr!void(failure(OpKind.unlinkAt, e));
    }

    IoResult!void rmdirOutcome(int e) const @safe nothrow @nogc
    {
        if (e == 0)
            return ioOk();
        if (e == ENOTEMPTY || e == EEXIST)
            return ioErr!void(ErrorKind.notEmpty, OpKind.rmdirAt, e);
        return ioErr!void(failure(OpKind.rmdirAt, e));
    }

    IoResult!void renameOutcome(int e) const @safe nothrow @nogc
    {
        if (e == 0)
            return ioOk();
        if (e == ENOTEMPTY || e == EEXIST)
            return ioErr!void(ErrorKind.notEmpty, OpKind.renameAt, e);
        return ioErr!void(failure(OpKind.renameAt, e));
    }

    IoResult!void renameNoReplaceOutcome(int e) const @safe nothrow @nogc
    {
        import core.stdc.errno : ENOTSUP;

        if (e == 0)
            return ioOk();
        if (e == EEXIST)
            return ioErr!void(ErrorKind.exists, OpKind.renameAt, e);
        // No such call, or a file system without the flag.
        if (e == ENOSYS || e == EINVAL || e == ENOTSUP)
            return ioErr!void(ErrorKind.unsupported, OpKind.renameAt, e);
        return ioErr!void(failure(OpKind.renameAt, e));
    }

    /// The raw descriptor behind a handle, for a ring submission.
    static int fdOf(Handle h) @safe pure nothrow @nogc => h.fd;

    /// The handle for a descriptor a ring completion returned.
    static Handle handleOf(int fd) @safe pure nothrow @nogc => Handle(fd);

    version (linux)
    {
        /// The result of a `statx` that failed with `e` or, for 0, filled `sx`:
        /// the same `Stat` `statAt` and `fstat` return.
        IoResult!Stat statxOutcome(int e, ref const Statx sx, StatMask mask)
            const @safe nothrow @nogc
            => e == 0 ? ioOk(statxToStat(sx, mask)) : ioErr!Stat(failure(OpKind.statAt, e));
    }

public:

    /// Starts a listing over a fresh descriptor for `dir` (VFN10).
    IoResult!Listing openListing(Handle dir) @safe nothrow @nogc
    {
        auto fresh = reopen(dir);
        if (fresh.hasError)
        {
            IoError e = fresh.error;
            e.op = OpKind.readDir;
            return ioErr!Listing(e);
        }
        auto d = (() @trusted => fdopendir(fresh.value.fd))();
        if (d is null)
        {
            const e = errno;
            (() @trusted => .close(fresh.value.fd))();
            return ioErr!Listing(failure(OpKind.readDir, e));
        }
        return ioOk(Listing(d));
    }

    /// Advances a listing, skipping `.` and `..`.
    IoResult!bool nextEntry(scope ref Listing listing, scope char[] buffer, out size_t nameLength,
        out EntryKind kind) @safe nothrow @nogc
    {
        while (true)
        {
            errno = 0;
            auto e = (() @trusted => readdir(listing.dir))();
            if (e is null)
                return errno == 0 ? ioOk(false) : ioErr!bool(failure(OpKind.readDir));
            const name = (() @trusted => entryName(e))();
            if (name == "." || name == "..")
                continue;
            if (buffer.length < name.length)
                return ioErr!bool(ErrorKind.bufferTooSmall, OpKind.readDir);
            buffer[0 .. name.length] = name[];
            nameLength = name.length;
            kind = (() @trusted => entryKind(e))();
            return ioOk(true);
        }
    }

    /// Ends a listing.
    void closeListing(scope ref Listing listing) @safe nothrow @nogc
    {
        if (listing.dir !is null)
            (() @trusted => closedir(listing.dir))();
        listing.dir = null;
    }

    /// A read-only private mapping of a file (VFB7), unmapped when destroyed.
    struct Mapping
    {
        private const(ubyte)[] data;

        @disable this(this);

        ~this() @trusted nothrow @nogc
        {
            import core.sys.posix.sys.mman : munmap;

            if (data.length)
                munmap(cast(void*) data.ptr, data.length);
            data = null;
        }

        /// The mapped bytes, valid while this mapping lives.
        const(ubyte)[] bytes() const return scope @safe pure nothrow @nogc => data;
    }

    /// Maps an open file read-only with `mmap` (VFO11); an empty file maps empty.
    IoResult!Mapping map(Handle h) @safe nothrow @nogc
    {
        import core.lifetime : move;
        import core.sys.posix.sys.mman : MAP_FAILED, MAP_PRIVATE, mmap, PROT_READ;

        stat_t st;
        if ((() @trusted => .fstat(h.fd, &st))() < 0)
            return ioErr!Mapping(failure(OpKind.read));
        Mapping m;
        if (st.st_size <= 0)
            return ioOk(move(m));
        if (cast(ulong) st.st_size > size_t.max)
            return ioErr!Mapping(ErrorKind.other, OpKind.read, 27, // EFBIG
                IoErrorStage.completion, "file too large to map");
        const length = cast(size_t) st.st_size;
        auto p = (() @trusted => mmap(null, length, PROT_READ, MAP_PRIVATE, h.fd, 0))();
        if (p == MAP_FAILED)
            return ioErr!Mapping(failure(OpKind.read));
        m.data = (() @trusted => (cast(const(ubyte)*) p)[0 .. length])();
        return ioOk(move(m));
    }

    /// Reads from an open file.
    IoResult!size_t read(Handle h, scope ubyte[] buffer) @safe nothrow @nogc
    {
        const n = (() @trusted => retry(() => cast(int) .read(h.fd, buffer.ptr, buffer.length)))();
        return n < 0 ? ioErr!size_t(failure(OpKind.read)) : ioOk(cast(size_t) n);
    }

    /// Writes to an open file.
    IoResult!size_t write(Handle h, scope const(ubyte)[] data) @safe nothrow @nogc
    {
        const n = (() @trusted => retry(() => cast(int) .write(h.fd, data.ptr, data.length)))();
        return n < 0 ? ioErr!size_t(failure(OpKind.write)) : ioOk(cast(size_t) n);
    }

    /// Flushes an open file to stable storage.
    IoResult!void sync(Handle h) @safe nothrow @nogc
    {
        version (Darwin)
        {
            // Plain `fsync` stops at the drive's cache there; `F_FULLFSYNC`
            // reaches the medium (store ST31). A file system that refuses it
            // fails the flush: no weaker one is reported as success (codex
            // review 18, finding 15).
            import core.sys.posix.fcntl : fcntl;

            enum int F_FULLFSYNC = 51;
            const full = (() @trusted => retry(() => fcntl(h.fd, F_FULLFSYNC)))();
            return full == 0 ? ioOk() : ioErr!void(failure(OpKind.fsync));
        }
        else
        {
            const r = (() @trusted => retry(() => fsync(h.fd)))();
            return r < 0 ? ioErr!void(failure(OpKind.fsync)) : ioOk();
        }
    }

    /// Closes a handle. `EINTR` is not retried: the descriptor is gone either way.
    IoResult!void close(Handle h) @safe nothrow @nogc
    {
        const r = (() @trusted => .close(h.fd))();
        return r < 0 && errno != EINTR ? ioErr!void(failure(OpKind.close)) : ioOk();
    }

    // ------------------------------------------------------- kernel resolver

    /// Whether the kernel resolves whole paths under `policy` (VFN5).
    bool wholePathFor(ResolvePolicy policy) @safe nothrow @nogc
    {
        if (forceComponentWalk || simulateWithdrawal)
            return false;
        version (linux)
            return resolverAvailable();
        else version (OSX)
            return policy.symlinks == SymlinkPolicy.none && policy.dotDot == DotDotPolicy.reject
                && policy.crossMounts && resolverAvailable();
        else
            return false;
    }

    /// Whether a probe found the kernel resolver withdrawn since a root chose
    /// it (VFR5).
    bool wholePathWithdrawn() const @safe nothrow @nogc
        => simulateWithdrawal || atomicLoad(resolverAbsent);

    /// How a root under `policy` detects mount crossings (VFN6).
    MountCheck mountCheckFor(ResolvePolicy policy) @safe nothrow @nogc
    {
        if (policy.crossMounts)
            return MountCheck.none;
        version (linux)
            return wholePathFor(policy) ? MountCheck.kernel : MountCheck.racy;
        else
            return MountCheck.racy;
    }

    /// Resolves `path` from `start` in one call (VFN5), retrying a reported
    /// race (VFN4). Its refusal is the result (VFR4).
    IoResult!Handle resolveWhole(Handle start, scope const(char)[] path, ResolvePolicy policy)
        @safe nothrow @nogc
    {
        char[maxSplicedPathLength + 1] z;
        if (!terminate(path.length ? path : ".", z))
            return ioErr!Handle(ErrorKind.nameTooLong, OpKind.resolve);
        version (linux)
        {
            const how = resolveHow(policy);
            return retryRaces(() @trusted {
                const fd = openat2(start.fd, z.ptr, how);
                return fd >= 0 ? fd : -errno;
            }, start, z, how, policy);
        }
        else version (OSX)
        {
            const fd = (() @trusted => retry(() => openat(start.fd, z.ptr,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)))();
            if (fd >= 0)
                return ioOk(Handle(fd));
            const e = errno;
            if (e == ELOOP)
                return ioErr!Handle(ErrorKind.symlinkRefused, OpKind.resolve, e);
            if (e == EINVAL && !probe())
            {
                atomicStore(resolverAbsent, true);
                return ioErr!Handle(ErrorKind.unsupported, OpKind.resolve, e,
                    IoErrorStage.probe, kernelWithdrawnContext);
            }
            return ioErr!Handle(failure(OpKind.resolve, e));
        }
        else
            return ioErr!Handle(ErrorKind.unsupported, OpKind.resolve);
    }

    // ------------------------------------------------------------ internals

private:

    static shared bool resolverAbsent;

    IoResult!Handle openDirectory(Handle dir, scope const(char)[] name, int flags)
        @safe nothrow @nogc
    {
        char[maxNameLength + 1] z;
        if (!terminate(name, z))
            return ioErr!Handle(ErrorKind.nameTooLong, OpKind.openAt);
        const fd = (() @trusted => retry(() => openat(dir.fd, z.ptr,
            flags | O_NOFOLLOW | O_CLOEXEC)))();
        if (fd >= 0)
            return ioOk(Handle(fd));
        const e = errno;
        // VFN2: ENOTDIR or ELOOP is a link or a non-directory; ask which.
        if (e == ENOTDIR || e == ELOOP || isBsdNoFollowErrno(e))
        {
            stat_t st;
            if ((() @trusted => fstatat(dir.fd, z.ptr, &st, AT_SYMLINK_NOFOLLOW))() == 0)
                return ioErr!Handle((st.st_mode & S_IFMT) == S_IFLNK
                    ? ErrorKind.symlinkRefused : ErrorKind.notADirectory, OpKind.openAt, e);
        }
        return ioErr!Handle(failure(OpKind.openAt, e));
    }

    bool isDirectoryAt(Handle dir, scope ref const char[maxNameLength + 1] z) @safe nothrow @nogc
    {
        stat_t st;
        return (() @trusted => fstatat(dir.fd, z.ptr, &st, AT_SYMLINK_NOFOLLOW))() == 0
            && (st.st_mode & S_IFMT) == S_IFDIR;
    }

    version (linux)
    {
        /// The `open_how` the whole-path resolver uses for `policy`.
        package(sparkles.event_horizon) static OpenHow resolveHow(ResolvePolicy policy)
            @safe pure nothrow @nogc
        {
            OpenHow how;
            how.flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC;
            how.resolve = RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS;
            if (policy.symlinks == SymlinkPolicy.none)
                how.resolve |= RESOLVE_NO_SYMLINKS;
            if (!policy.crossMounts)
                how.resolve |= RESOLVE_NO_XDEV;
            return how;
        }

        /**
        The whole-path resolver's loop, shared with `RingVfs`: `attempt` makes
        one `openat2` call and returns the descriptor or `-errno`. A reported
        race (`EAGAIN`) is retried up to the race retry limit (VFN4); an
        interruption (`EINTR`) is retried without counting against it.
        */
        package(sparkles.event_horizon)
        IoResult!Handle retryRaces(Attempt)(scope Attempt attempt, Handle start,
            scope ref const char[maxSplicedPathLength + 1] z, ref const OpenHow how,
            ResolvePolicy policy)
        {
            for (uint races = 0; races <= raceRetries;)
            {
                if (injectedRaces() > 0)
                {
                    --injectedRaces();
                    ++races;
                    continue;
                }
                const res = attempt();
                if (res >= 0)
                    return ioOk(Handle(res));
                if (-res == EINTR)
                    continue; // an interruption is not a race (VFN4)
                if (-res == EAGAIN)
                {
                    ++races;
                    continue;
                }
                return ioErr!Handle(classifyOpenat2(start, z, how, -res, policy));
            }
            return ioErr!Handle(ErrorKind.raceRetryExhausted, OpKind.resolve, EAGAIN);
        }

        /// The test double of VFN4: this many of the calling thread's next
        /// `openat2` attempts report `EAGAIN` without being made. Present in
        /// every build: `retryRaces` is a template, and a consumer's test root
        /// instantiating it must get the library's code (build-graph BGV4).
        /// Attempts made on another thread, such as `RingVfs`'s offloaded ones,
        /// do not see it.
        package(sparkles.event_horizon) static ref int injectedRaces()() @safe nothrow @nogc
        {
            static int count;
            return count;
        }

        /// The classification of a failed `openat2` with errno `e`, shared with
        /// `RingVfs`, which submits the same call to the ring.
        package(sparkles.event_horizon)
        IoError classifyOpenat2(Handle start, scope ref const char[maxSplicedPathLength + 1] z,
            ref const OpenHow how, int e, ResolvePolicy policy) @safe nothrow @nogc
        {
            if (e == ELOOP)
                return IoError(policy.symlinks == SymlinkPolicy.none
                    ? ErrorKind.symlinkRefused : ErrorKind.symlinkLoop, e, OpKind.resolve);
            if (e == EXDEV)
            {
                // VFN2: a crossing or an escape? Look again without NO_XDEV.
                if (how.resolve & RESOLVE_NO_XDEV)
                {
                    OpenHow probeHow = how;
                    probeHow.flags = O_PATH | O_CLOEXEC;
                    probeHow.resolve &= ~RESOLVE_NO_XDEV;
                    const fd = (() @trusted => openat2(start.fd, z.ptr, probeHow))();
                    if (fd >= 0)
                    {
                        (() @trusted => .close(fd))();
                        return IoError(ErrorKind.crossesMount, e, OpKind.resolve);
                    }
                }
                return IoError(ErrorKind.escapesRoot, e, OpKind.resolve);
            }
            if ((e == ENOSYS || e == EPERM) && !probe())
            {
                atomicStore(resolverAbsent, true);
                return IoError(ErrorKind.unsupported, e, OpKind.resolve, IoErrorStage.probe,
                    kernelWithdrawnContext);
            }
            return errnoError(e, OpKind.resolve);
        }
    }

    // Probes the kernel resolver once; absence is cached, presence never (VFN3).
    static bool resolverAvailable() @safe nothrow @nogc
    {
        if (atomicLoad(resolverAbsent))
            return false;
        if (!probe())
        {
            atomicStore(resolverAbsent, true);
            return false;
        }
        return true;
    }

    static bool probe() @safe nothrow @nogc
    {
        if (atomicLoad(resolverAbsent))
            return false;
        version (linux)
        {
            OpenHow how;
            how.flags = O_PATH | O_CLOEXEC;
            how.resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS;
            const fd = (() @trusted => openat2(AT_FDCWD, ".".ptr, how))();
            if (fd >= 0)
            {
                (() @trusted => .close(fd))();
                return true;
            }
            return errno != ENOSYS && errno != EPERM && errno != EINVAL;
        }
        else version (OSX)
        {
            const fd = (() @trusted => openat(AT_FDCWD, "/".ptr,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY))();
            if (fd >= 0)
            {
                (() @trusted => .close(fd))();
                return true;
            }
            return false;
        }
        else
            return false;
    }
}

// ---------------------------------------------------------------- helpers

private:

/// Copies `s` with a NUL into `z`; false if it does not fit or holds a NUL.
package(sparkles.event_horizon) bool terminate(size_t N)(scope const(char)[] s, ref char[N] z)
    @safe pure nothrow @nogc
{
    if (s.length >= N)
        return false;
    foreach (c; s)
        if (c == '\0')
            return false;
    z[0 .. s.length] = s[];
    z[s.length] = '\0';
    return true;
}

/// The `FsType` of a Linux `statfs` magic number (VFB11).
package(sparkles.event_horizon) FsType linuxFsType(long magic) @safe pure nothrow @nogc
{
    switch (magic)
    {
        case 0xEF53: return FsType.ext4; // ext2, ext3 and ext4 share it
        case 0x58465342: return FsType.xfs;
        case 0x9123683E: return FsType.btrfs;
        case 0x01021994: return FsType.tmpfs;
        case 0x794C7630: return FsType.overlay;
        case 0x2FC12FC1: return FsType.zfs;
        case 0xF2F52010: return FsType.f2fs;
        case 0x6969: return FsType.nfs;
        case 0xFE534D42, 0xFF534D42, 0x517B: return FsType.smb; // smb2, cifs, smb
        case 0x65735546: return FsType.fuse;
        case 0x01021997: return FsType.ninep;
        case 0x6A656A63: return FsType.virtiofs;
        default: return FsType.other;
    }
}

/// The `FsType` of a Darwin `f_fstypename` (VFB11).
package(sparkles.event_horizon) FsType darwinFsType(scope const(char)[] name) @safe pure nothrow @nogc
{
    switch (name)
    {
        case "apfs": return FsType.apfs;
        case "nfs": return FsType.nfs;
        case "smbfs": return FsType.smb;
        case "macfuse", "osxfuse", "fusefs": return FsType.fuse;
        default: return FsType.other;
    }
}

/// The text of a NUL-terminated fixed-size field.
const(char)[] cStringOf(return scope const(char)[] field) @safe pure nothrow @nogc
{
    size_t n;
    while (n < field.length && field[n])
        ++n;
    return field[0 .. n];
}

/// Repeats a call while it fails with `EINTR`.
int retry(scope int delegate() @system nothrow @nogc call) @system nothrow @nogc
{
    int r;
    do
        r = call();
    while (r < 0 && errno == EINTR);
    return r;
}

bool isBsdNoFollowErrno(int e) @safe pure nothrow @nogc
{
    version (FreeBSD)
    {
        import core.stdc.errno : EMLINK;

        return e == EMLINK;
    }
    else version (NetBSD)
        return e == 79; // EFTYPE
    else
        return false;
}

IoError failure(OpKind op, int e) @safe nothrow @nogc => errnoError(e, op);
IoError failure(OpKind op) @safe nothrow @nogc => errnoError(errno, op);

/// The portable kind of an `errno` (VFN1).
/// Every open here refuses to follow a link, so `ELOOP` means the link was
/// refused, not that a chain of them ran too long.
IoError errnoError(int e, OpKind op) @safe pure nothrow @nogc
    => IoError(e == ELOOP ? ErrorKind.symlinkRefused : errnoKind(e), e, op);

package(sparkles.event_horizon) Stat toStat(ref const stat_t st, StatMask mask)
    @safe pure nothrow @nogc
{
    Stat s;
    switch (st.st_mode & S_IFMT)
    {
        case S_IFREG: s.kind = EntryKind.regular; break;
        case S_IFDIR: s.kind = EntryKind.directory; break;
        case S_IFLNK: s.kind = EntryKind.symlink; break;
        default: s.kind = EntryKind.other; break;
    }
    s.executable = (st.st_mode & octal100) != 0;
    s.size = st.st_size;
    s.device = st.st_dev;
    s.permissions = st.st_mode & octal7777;
    s.hasLinks = true;
    s.links = st.st_nlink;
    if (mask & StatMask.identity)
    {
        s.hasIdentity = true;
        s.inode = st.st_ino;
    }
    if (mask & StatMask.mtime)
    {
        s.hasMtime = true;
        static if (__traits(compiles, st.st_mtim))
            s.mtimeNs = st.st_mtim.tv_sec * 1_000_000_000L + st.st_mtim.tv_nsec;
        else static if (__traits(compiles, st.st_mtimespec))
            s.mtimeNs = st.st_mtimespec.tv_sec * 1_000_000_000L + st.st_mtimespec.tv_nsec;
        else static if (__traits(compiles, st.st_mtimensec)) // AArch64's and others' layout in druntime
            s.mtimeNs = st.st_mtime * 1_000_000_000L + st.st_mtimensec;
        else
            s.mtimeNs = st.st_mtime * 1_000_000_000L;
    }
    if (mask & StatMask.change)
    {
        s.hasCtime = true;
        static if (__traits(compiles, st.st_ctim))
            s.ctimeNs = st.st_ctim.tv_sec * 1_000_000_000L + st.st_ctim.tv_nsec;
        else static if (__traits(compiles, st.st_ctimespec))
            s.ctimeNs = st.st_ctimespec.tv_sec * 1_000_000_000L + st.st_ctimespec.tv_nsec;
        else static if (__traits(compiles, st.st_ctimensec))
            s.ctimeNs = st.st_ctime * 1_000_000_000L + st.st_ctimensec;
        else
            s.ctimeNs = st.st_ctime * 1_000_000_000L;
    }
    return s;
}

version (linux)
{
    /**
    The `Stat` `toStat` makes from `fstatat`, made from `statx` instead. The
    device is encoded as 64-bit Linux's `stat` encodes it (`new_encode_dev`), so a
    device compared across the two paths compares equal. A time or the identity
    the file system did not fill (its bit clear in `stx_mask`) is reported as
    absent, not as a zero that a fingerprint would trust (FSC3).
    */
    package(sparkles.event_horizon)
    Stat statxToStat(ref const Statx sx, StatMask mask) @safe pure nothrow @nogc
    {
        import sparkles.event_horizon.sys.posix : STATX_CTIME, STATX_INO, STATX_MTIME, STATX_NLINK;

        if (!(sx.stx_mask & STATX_MTIME))
            mask &= ~StatMask.mtime;
        if (!(sx.stx_mask & STATX_INO))
            mask &= ~StatMask.identity;
        if (!(sx.stx_mask & STATX_CTIME))
            mask &= ~StatMask.change;
        stat_t st;
        st.st_mode = sx.stx_mode;
        st.st_size = sx.stx_size;
        st.st_nlink = cast(typeof(st.st_nlink)) sx.stx_nlink;
        st.st_ino = sx.stx_ino;
        const ulong major = sx.stx_dev_major, minor = sx.stx_dev_minor;
        st.st_dev = cast(typeof(st.st_dev))((minor & 0xff) | (major << 8) | ((minor & ~0xffUL) << 12));
        static if (__traits(compiles, st.st_mtim))
        {
            st.st_mtim.tv_sec = sx.stx_mtime.tv_sec;
            st.st_mtim.tv_nsec = sx.stx_mtime.tv_nsec;
        }
        else
        {
            st.st_mtime = sx.stx_mtime.tv_sec;
            static if (__traits(compiles, st.st_mtimensec))
                st.st_mtimensec = sx.stx_mtime.tv_nsec;
        }
        static if (__traits(compiles, st.st_ctim))
        {
            st.st_ctim.tv_sec = sx.stx_ctime.tv_sec;
            st.st_ctim.tv_nsec = sx.stx_ctime.tv_nsec;
        }
        else
        {
            st.st_ctime = sx.stx_ctime.tv_sec;
            static if (__traits(compiles, st.st_ctimensec))
                st.st_ctimensec = sx.stx_ctime.tv_nsec;
        }
        auto s = toStat(st, mask);
        if (!(sx.stx_mask & STATX_NLINK))
        {
            s.hasLinks = false; // not filled: absent, not a count to trust
            s.links = 0;
        }
        return s;
    }

    /// A time keeps its nanoseconds through `stat_t`, whichever layout druntime
    /// gives it (`st_mtim`, or `st_mtime` and `st_mtimensec` as on AArch64).
    @("vfs.statxToStat.keepsNanoseconds")
    @safe pure nothrow @nogc unittest
    {
        import sparkles.base.vfs.types : StatMask;
        import sparkles.event_horizon.sys.posix : STATX_CTIME, STATX_MTIME;

        Statx sx;
        sx.stx_mask = STATX_MTIME | STATX_CTIME;
        sx.stx_mtime.tv_sec = 1_795_960_617;
        sx.stx_mtime.tv_nsec = 337_631_900;
        sx.stx_ctime.tv_sec = 1_795_960_618;
        sx.stx_ctime.tv_nsec = 7;
        const s = statxToStat(sx, cast(StatMask)(StatMask.mtime | StatMask.change));
        assert(s.mtimeNs == 1_795_960_617_337_631_900L);
        assert(s.ctimeNs == 1_795_960_618_000_000_007L);
    }
}

enum uint octal100 = 64, octal7777 = 4095;

const(char)[] entryName(return scope dirent* e) @system pure nothrow @nogc
{
    size_t n;
    while (n < e.d_name.length && e.d_name[n] != '\0')
        ++n;
    return e.d_name[0 .. n];
}

EntryKind entryKind(scope dirent* e) @system pure nothrow @nogc
{
    import core.sys.posix.dirent : DT_DIR, DT_LNK, DT_REG, DT_UNKNOWN;

    switch (e.d_type)
    {
        case DT_DIR: return EntryKind.directory;
        case DT_REG: return EntryKind.regular;
        case DT_LNK: return EntryKind.symlink;
        case DT_UNKNOWN: return EntryKind.unknown;
        default: return EntryKind.other;
    }
}
