/**
The backend concept (VFB1–VFB3): what a type must provide for the capability
VFS's handles and algorithms to run over it.

A backend is a set of single-name primitives over `(V.Handle, name)`, each
returning an `IoResult` when the operation completes (VFB2). Lexical checks,
rights and policy live above the backend; a primitive does exactly the system
call (or its in-memory equivalent) it names, never follows the named entry
(VFO2), and classifies its failure itself (VFN1).

Primitives:

$(TABLE
$(TR $(TH Primitive) $(TH Result))
$(TR $(TD `openRootDir(path)`) $(TD the ambient open behind `openRoot`; follows links))
$(TR $(TD `openDirAt(dir, name)`) $(TD a directory handle; `symlinkRefused` for a link))
$(TR $(TD `reopen(dir)`) $(TD a new handle to the same directory, by opening `.`))
$(TR $(TD `openFileAt(dir, name, mode, sharing)`) $(TD a file handle))
$(TR $(TD `mkdirAt(dir, name, sharing)`) $(TD nothing))
$(TR $(TD `statAt(dir, name, mask)`, `fstat(h, mask)`) $(TD a `Stat`))
$(TR $(TD `readlinkAt(dir, name, buffer)`) $(TD the target's length, written to `buffer`))
$(TR $(TD `symlinkAt(dir, name, target)`) $(TD nothing))
$(TR $(TD `unlinkAt`, `rmdirAt`) $(TD nothing))
$(TR $(TD `renameAt(dir, name, dstDir, dstName)`) $(TD nothing))
$(TR $(TD `openListing(dir)`) $(TD a `V.Listing` independent of every other))
$(TR $(TD `nextEntry(listing, buffer, nameLength, kind)`) $(TD `false` at the end))
$(TR $(TD `closeListing(listing)`) $(TD nothing; cannot fail))
$(TR $(TD `read`, `write`) $(TD a byte count))
$(TR $(TD `sync`, `close`) $(TD nothing))
)

Optional: `bool wholePathFor(ResolvePolicy)` with
`resolveWhole(dir, path, policy)`, a kernel resolver (VFB3);
`MountCheck mountCheckFor(ResolvePolicy)`; and, for a backend whose handles
carry their own access, a trailing `Rights` argument to `openRootDir`,
`openDirAt`, `reopen` and `resolveWhole`, which opens the directory with only
the operating-system access those rights need (VFN11).

Optional, for an atomic write that must not replace or must keep a mode
(VFO9, VFB8): `renameNoReplaceAt(dir, name, dstDir, dstName)`, a rename that
fails with `exists` rather than replace, and with `unsupported` where the
file system cannot; `linkAt(dir, name, dstDir, dstName)`, a hard link,
`exists` if the name is taken; and `setPermissions(file, bits)`, which sets an
open file's permission bits exactly, regardless of the umask.
*/
module sparkles.base.vfs.concept;

import sparkles.base.io.errors : IoResult;
import sparkles.base.vfs.types : EntryKind, FsInfo, LockKind, MountCheck, OpenMode, ResolvePolicy, Rights,
    Sharing, Stat, StatMask;

/// Whether `V` is a capability VFS backend (VFB1).
enum isVfs(V) = is(V.Handle) && is(V.Listing) && __traits(compiles, (
        ref V v, V.Handle h, ref V.Listing l, scope const(char)[] n, scope char[] buf,
        scope ubyte[] data, scope const(ubyte)[] cdata, Sharing s, OpenMode m, StatMask mask) {
    IoResult!(V.Handle) root = v.openRootDir(n);
    IoResult!(V.Handle) dir = v.openDirAt(h, n);
    IoResult!(V.Handle) again = v.reopen(h);
    IoResult!(V.Handle) file = v.openFileAt(h, n, m, s);
    IoResult!void mk = v.mkdirAt(h, n, s);
    IoResult!Stat st = v.statAt(h, n, mask);
    IoResult!Stat fst = v.fstat(h, mask);
    IoResult!size_t link = v.readlinkAt(h, n, buf);
    IoResult!void sym = v.symlinkAt(h, n, n);
    IoResult!void ul = v.unlinkAt(h, n);
    IoResult!void rd = v.rmdirAt(h, n);
    IoResult!void rn = v.renameAt(h, n, h, n);
    IoResult!(V.Listing) lst = v.openListing(h);
    size_t len;
    EntryKind kind;
    IoResult!bool more = v.nextEntry(l, buf, len, kind);
    v.closeListing(l);
    IoResult!size_t r = v.read(h, data);
    IoResult!size_t w = v.write(h, cdata);
    IoResult!void sy = v.sync(h);
    IoResult!void cl = v.close(h);
});

/**
Whether `V` offers mapping (VFB7): a move-only `V.Mapping`, from
`map(handle)`, whose `bytes` are the file's contents until it is destroyed.
*/
enum hasMap(V) = is(V.Mapping) && __traits(compiles, (ref V v, V.Handle h) {
    IoResult!(V.Mapping) m = v.map(h);
    const(ubyte)[] b = m.value.bytes;
});

/**
Whether `V` reports the absolute path of a directory it holds (VFB9):
`pathOf(dir, buffer)`, its length written into `buffer`. `symlinkTo` needs it.
*/
enum hasPathOf(V) = __traits(compiles, (ref V v, V.Handle h, scope char[] buffer) {
    IoResult!size_t n = v.pathOf(h, buffer);
});

/// Whether `V` offers a whole-path resolver (VFB3).
enum hasWholePathResolver(V) = __traits(compiles, (ref V v, V.Handle h,
        scope const(char)[] path, ResolvePolicy p) {
    bool b = v.wholePathFor(p);
    IoResult!(V.Handle) r = v.resolveWhole(h, path, p);
});

/// The mount check a backend reports for a policy (VFR2): its own answer if
/// it declares one, otherwise a device comparison when crossings are refused.
MountCheck mountCheckOf(V)(ref V vfs, ResolvePolicy policy)
{
    static if (__traits(compiles, vfs.mountCheckFor(policy)))
        return vfs.mountCheckFor(policy);
    else
        return policy.crossMounts ? MountCheck.none : MountCheck.racy;
}

/// Whether `V` can open a directory for search only (VFN14):
/// `openSearchAt(dir, name)`, used by the walk for the directories it passes
/// through.
enum hasSearchOpen(V) = __traits(compiles, (ref V v, V.Handle h, scope const(char)[] n) {
    IoResult!(V.Handle) r = v.openSearchAt(h, n);
});

/// Whether `V` opens a directory with only the access its rights need
/// (VFN11): `openRootDir`, `openDirAt` and `reopen` take a trailing `Rights`.
enum opensWithRights(V) = __traits(compiles, (ref V v, V.Handle h, scope const(char)[] n,
        Rights r) {
    IoResult!(V.Handle) root = v.openRootDir(n, r);
    IoResult!(V.Handle) dir = v.openDirAt(h, n, r);
    IoResult!(V.Handle) again = v.reopen(h, r);
});

/// `vfs.openRootDir(path)`, with `rights` where the backend takes them (VFN11).
IoResult!(V.Handle) openRootDirFor(V)(auto ref V vfs, scope const(char)[] path, Rights rights)
{
    static if (opensWithRights!V)
        return vfs.openRootDir(path, rights);
    else
        return vfs.openRootDir(path);
}

/// `vfs.openDirAt(dir, name)`, with `rights` where the backend takes them (VFN11).
IoResult!(V.Handle) openDirAtFor(V, H)(auto ref V vfs, H dir, scope const(char)[] name,
    Rights rights)
{
    static if (opensWithRights!V)
        return vfs.openDirAt(dir, name, rights);
    else
        return vfs.openDirAt(dir, name);
}

/// `vfs.reopen(dir)`, with `rights` where the backend takes them (VFN11).
IoResult!(V.Handle) reopenFor(V, H)(auto ref V vfs, H dir, Rights rights)
{
    static if (opensWithRights!V)
        return vfs.reopen(dir, rights);
    else
        return vfs.reopen(dir);
}

/// `vfs.resolveWhole(dir, path, policy)`, with `rights` where the backend
/// takes them (VFN11).
IoResult!(V.Handle) resolveWholeFor(V, H)(auto ref V vfs, H dir, scope const(char)[] path,
    ResolvePolicy policy, Rights rights)
{
    static if (__traits(compiles, vfs.resolveWhole(dir, path, policy, rights)))
        return vfs.resolveWhole(dir, path, policy, rights);
    else
        return vfs.resolveWhole(dir, path, policy);
}

/// Whether the kernel resolver `vfs` chose for a root has since been found
/// withdrawn (VFR5): the backend's `wholePathWithdrawn()`, or false.
bool resolverWithdrawn(V)(ref V vfs)
{
    static if (__traits(compiles, vfs.wholePathWithdrawn()))
        return vfs.wholePathWithdrawn();
    else
        return false;
}

/// Whether `V` offers a rename that never replaces its destination (VFB8).
enum hasRenameNoReplace(V) = __traits(compiles, (ref V v, V.Handle h, scope const(char)[] n) {
    IoResult!void r = v.renameNoReplaceAt(h, n, h, n);
});

/// Whether `V` offers a hard link from one name to another (VFB8).
enum hasLinkAt(V) = __traits(compiles, (ref V v, V.Handle h, scope const(char)[] n) {
    IoResult!void r = v.linkAt(h, n, h, n);
});

/**
Whether `V` offers advisory whole-file locks (VFB10): `lockFile(file, kind,
wait)` takes a `LockKind` lock on the file a handle names, failing with
`wouldBlock` when another open file holds a conflicting one and `wait` is
false; `unlockFile(file)` drops it. A lock belongs to the open file (on POSIX,
the open file description, as `flock` locks are): two opens of one file
conflict even in one process, and the lock ends when the open file is
closed. Taking a lock of the other kind on a handle that holds one converts
it.
*/
enum hasFileLock(V) = __traits(compiles, (ref V v, V.Handle h, LockKind k) {
    IoResult!void r = v.lockFile(h, k, false);
    IoResult!void u = v.unlockFile(h);
});

/// Whether `V` can set an open file's permission bits exactly (VFB8).
enum hasSetPermissions(V) = __traits(compiles, (ref V v, V.Handle h, uint bits) {
    IoResult!void r = v.setPermissions(h, bits);
});

/**
Whether `V` reports the file system an open handle is on (VFB11):
`fsInfo(handle)` gives its kernel-reported `FsType` and whether the handle
names the root of a mount, a bind mount of one file or of a directory of the
same file system included.
*/
enum hasFsInfo(V) = __traits(compiles, (ref V v, V.Handle h) {
    IoResult!FsInfo r = v.fsInfo(h);
});
