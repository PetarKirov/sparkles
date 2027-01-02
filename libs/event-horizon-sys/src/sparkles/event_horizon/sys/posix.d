/**
POSIX declarations the capability VFS's blocking backend needs and druntime
lacks: `openat2(2)` on Linux, `fdopendir`, and the open flags druntime does
not define for every platform (`O_DIRECTORY`, `O_CLOEXEC`, `O_SEARCH`,
`O_NOFOLLOW_ANY` on Darwin).
*/
module sparkles.event_horizon.sys.posix;

version (Posix):

// `Darwin` is not predefined; druntime declares it from these, and so do we.
version (OSX) version = Darwin;
else version (iOS) version = Darwin;
else version (TVOS) version = Darwin;
else version (WatchOS) version = Darwin;

public import core.sys.posix.dirent : DIR, closedir, dirent, readdir;
public import core.sys.posix.fcntl : AT_FDCWD, AT_REMOVEDIR, AT_SYMLINK_NOFOLLOW, O_CREAT,
    O_EXCL, O_NOFOLLOW, O_RDONLY, O_RDWR, O_TRUNC, O_WRONLY, O_APPEND, openat;
public import core.sys.posix.sys.stat : fstat, fstatat, mkdirat, stat_t, S_IFMT, S_IFDIR,
    S_IFREG, S_IFLNK;
public import core.sys.posix.unistd : close, fsync, read, readlinkat, symlinkat, unlinkat, write;
public import core.sys.posix.stdio : renameat;
public import core.sys.posix.fcntl : O_NONBLOCK;
public import core.sys.posix.sys.stat : fchmod;
public import core.sys.posix.unistd : linkat;

/**
A rename that fails with `EEXIST` rather than replace its destination:
`renameat2(…, RENAME_NOREPLACE)` on Linux, `renameatx_np(…, RENAME_EXCL)` on
Darwin. Elsewhere, or on a Linux architecture this does not know, `-1` with
`ENOSYS`; a file system without the flag reports `EINVAL` (Linux) or `ENOTSUP`.
*/
int renameNoReplace(int fromDir, scope const(char)* from, int toDir, scope const(char)* to)
    @system nothrow @nogc
{
    version (linux)
    {
        version (X86_64) enum long number = 316;
        else version (AArch64) enum long number = 276;
        else version (X86) enum long number = 353;
        else version (ARM) enum long number = 382;
        else version (RISCV64) enum long number = 276;
        else enum long number = -1;
        static if (number >= 0)
        {
            import core.sys.linux.unistd : syscall;

            enum uint RENAME_NOREPLACE = 1;
            return cast(int) syscall(number, fromDir, from, toDir, to, RENAME_NOREPLACE);
        }
    }
    else version (Darwin)
    {
        enum uint RENAME_EXCL = 4;
        return renameatx_np(fromDir, from, toDir, to, RENAME_EXCL);
    }
    import core.stdc.errno : errno, ENOSYS;

    errno = ENOSYS;
    return -1;
}

/// `flock(2)`: a whole-file advisory lock owned by the open file description.
/// The same operation values on Linux and Darwin.
extern (C) int flock(int fd, int operation) nothrow @nogc;
enum int LOCK_SH = 1; /// a shared lock
enum int LOCK_EX = 2; /// an exclusive lock
enum int LOCK_NB = 4; /// fail with `EWOULDBLOCK` rather than wait
enum int LOCK_UN = 8; /// drop the lock

version (Darwin)
    private extern (C) int renameatx_np(int fromfd, scope const(char)* from, int tofd,
        scope const(char)* to, uint flags) nothrow @nogc;

version (linux)
{
    public import core.sys.posix.fcntl : O_CLOEXEC, O_DIRECTORY, O_PATH;

    /// `open_how` of `openat2(2)`.
    struct OpenHow
    {
        ulong flags;   ///
        ulong mode;    ///
        ulong resolve; ///
    }

    /// `resolve` flags of `openat2(2)`.
    enum ulong RESOLVE_NO_XDEV = 0x01;
    /// ditto
    enum ulong RESOLVE_NO_MAGICLINKS = 0x02;
    /// ditto
    enum ulong RESOLVE_NO_SYMLINKS = 0x04;
    /// ditto
    enum ulong RESOLVE_BENEATH = 0x08;

    /// `openat2` has the same number on every architecture (asm-generic).
    enum long SYS_openat2 = 437;

    /// Calls `openat2(2)`; Android reports `ENOSYS` without entering seccomp.
    int openat2(int dirfd, scope const(char)* path, ref const OpenHow how) @system nothrow @nogc
    {
        version (Android)
        {
            // Android's app sandbox can kill the process for this syscall,
            // rather than returning an errno. Even probing it is unsafe; use
            // the VFS component walk, as on a kernel without openat2.
            import core.stdc.errno : errno, ENOSYS;
            errno = ENOSYS;
            return -1;
        }
        else
        {
            import core.sys.linux.unistd : syscall;
            return cast(int) syscall(SYS_openat2, dirfd, path, &how, OpenHow.sizeof);
        }
    }

    /// Android never issues an openat2 probe, even outside an app sandbox.
    version (Android)
    @("posix.openat2.androidUsesComponentWalk")
    @system nothrow @nogc unittest
    {
        import core.stdc.errno : errno, ENOSYS;
        OpenHow how;
        errno = 0;
        assert(openat2(AT_FDCWD, ".".ptr, how) == -1);
        assert(errno == ENOSYS);
    }

    /// The flag that opens a directory for search only (VFN14).
    enum int searchOnlyFlag = O_PATH | O_DIRECTORY;

    /// A `struct statx` mirror (kernel UAPI layout, 256 bytes).
    struct Statx
    {
        uint stx_mask;             /// which fields the kernel filled
        uint stx_blksize;          /// preferred I/O block size
        ulong stx_attributes;      /// file attributes
        uint stx_nlink;            /// hard links
        uint stx_uid;              /// owner
        uint stx_gid;              /// group
        ushort stx_mode;           /// type and permissions
        ushort[1] __spare0;
        ulong stx_ino;             /// inode
        ulong stx_size;            /// size in bytes
        ulong stx_blocks;          /// 512-byte blocks allocated
        ulong stx_attributes_mask; /// which attributes are supported
        StatxTimestamp stx_atime;  /// access
        StatxTimestamp stx_btime;  /// birth
        StatxTimestamp stx_ctime;  /// change
        StatxTimestamp stx_mtime;  /// modification
        uint stx_rdev_major;       /// device, for special files
        uint stx_rdev_minor;       /// ditto
        uint stx_dev_major;        /// the containing device
        uint stx_dev_minor;        /// ditto
        ulong stx_mnt_id;          /// mount id
        uint stx_dio_mem_align;    /// direct-I/O alignment
        uint stx_dio_offset_align; /// ditto
        ulong[12] __spare3;
    }

    static assert(Statx.sizeof == 256);

    /// One `statx` timestamp.
    struct StatxTimestamp
    {
        long tv_sec;  ///
        uint tv_nsec; ///
        int __reserved;
    }

    /// `STATX_BASIC_STATS`: every field `fstatat` fills.
    enum uint STATX_BASIC_STATS = 0x7FF;
    /// The `stx_mask` bits of the fields a `Stat` may claim: a file system
    /// that cannot supply one leaves its bit clear.
    enum uint STATX_MTIME = 0x40;
    enum uint STATX_CTIME = 0x80; /// ditto
    enum uint STATX_INO = 0x100;  /// ditto
    enum uint STATX_NLINK = 0x4;  /// ditto
    /// `statx` of the descriptor itself rather than a name under it.
    enum int AT_EMPTY_PATH = 0x1000;
    /// `stx_attributes`: the entry is the root of a mount, a bind mount
    /// included (Linux 5.8).
    enum ulong STATX_ATTR_MOUNT_ROOT = 0x2000;

    /// `statx(2)`.
    extern (C) int statx(int dirfd, scope const(char)* path, int flags, uint mask, Statx* buf)
        nothrow @nogc;

    /// The head of Linux's `struct statfs`: `f_type` is its first field, a
    /// `long` on every architecture; the rest is room for the remainder.
    struct Statfs
    {
        import core.stdc.config : c_long;

        c_long f_type; /// the file system's magic number
        ubyte[256] rest;
    }

    /// `fstatfs(2)`.
    extern (C) int fstatfs(int fd, Statfs* buf) nothrow @nogc;
}
else version (Darwin)
{
    enum int O_DIRECTORY = 0x00100000; ///
    enum int O_CLOEXEC = 0x01000000;   ///
    enum int O_EXEC = 0x40000000;      ///
    enum int O_SEARCH = O_EXEC | O_DIRECTORY; ///
    /// Refuses a symbolic link in any component of the path (macOS 11+).
    enum int O_NOFOLLOW_ANY = 0x20000000;

    /// Darwin's `struct statfs`, in its 64-bit-inode layout, the only one on
    /// arm64 and the `$INODE64` one on x86_64.
    struct Statfs
    {
        uint f_bsize;              ///
        int f_iosize;              ///
        ulong f_blocks;            ///
        ulong f_bfree;             ///
        ulong f_bavail;            ///
        ulong f_files;             ///
        ulong f_ffree;             ///
        int[2] f_fsid;             ///
        uint f_owner;              ///
        uint f_type;               ///
        uint f_flags;              ///
        uint f_fssubtype;          ///
        char[16] f_fstypename;     /// the file system's name, NUL-terminated
        char[1024] f_mntonname;    /// where it is mounted
        char[1024] f_mntfromname;  ///
        uint f_flags_ext;          ///
        uint[7] f_reserved;        ///
    }
    static assert(Statfs.sizeof == 2168);

    version (X86_64)
        pragma(mangle, "fstatfs$INODE64") extern (C) int fstatfs(int fd, Statfs* buf) nothrow @nogc;
    else
        extern (C) int fstatfs(int fd, Statfs* buf) nothrow @nogc; /// `fstatfs(2)`

    /// ditto
    enum int searchOnlyFlag = O_SEARCH;
}
else version (FreeBSD)
{
    public import core.sys.posix.fcntl : O_CLOEXEC, O_DIRECTORY;

    enum int O_EXEC = 0x00040000;   ///
    enum int O_SEARCH = O_EXEC;     ///
    /// ditto
    enum int searchOnlyFlag = O_SEARCH | O_DIRECTORY;
}
else
{
    public import core.sys.posix.fcntl : O_CLOEXEC, O_DIRECTORY;

    /// No search-only open: the walk falls back to read access.
    enum int searchOnlyFlag = 0;
}

version (OSX)
{
    version (X86_64)
    {
        pragma(mangle, "fdopendir$INODE64")
        extern (C) DIR* fdopendir(int fd) nothrow @nogc @system;
    }
    else
        extern (C) DIR* fdopendir(int fd) nothrow @nogc @system;
}
else
    extern (C) DIR* fdopendir(int fd) nothrow @nogc @system; ///
