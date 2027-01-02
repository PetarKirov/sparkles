---
status: accepted
owner: sparkles:event-horizon
reviewed: 2026-10-05
---

# Capability VFS — Backends

A backend turns the capability VFS's operations into effects on some file
system: a tree in memory, blocking system calls, or operations submitted to
the event loop. This page states what a backend must do so that callers get
the contract of [SPEC.md](./SPEC.md) unchanged on every backend and platform:
the shape every backend shares, how native results become portable errors,
how a native backend resolves paths with the kernel's help, how it opens,
lists and deletes, and what the in-memory backend models.

A caller never needs this page. Requirements here refine guarantees stated in
SPEC.md, and each one links the guarantee it serves. Each requirement's check
is listed in [testing.md](./testing.md#backends-vfb); delivery order is in
[PLAN.md](./PLAN.md) and the reasoning in [decisions.md](./decisions.md).

## 1. The backend concept (`VFB`)

<a id="vfb1-the-concept"></a>
**VFB1: The concept.** `isVfs!V` **must** be true exactly when `V` provides a
`Handle` type and, over `(V.Handle, name)`, the single-name primitives of
[`VFO3`](./SPEC.md#vfo3-the-operation-set), plus `reopen` (a new handle to a
directory, by opening `.`), `close`, `read`, `write`, `sync` and the listing
primitives, each returning `IoResult`. The algorithms
(`walk`, `walkAll`, `removeTree`, `writeFileAtomic`) are written once, over
the concept, in `sparkles:base`.

<a id="vfb2-direct-style"></a>
**VFB2: Direct-style calls.** A backend operation **must** return its result
when the operation completes. The asynchronous backend suspends the calling
fiber until then; the others return at once. The same algorithm code runs on
every backend.

_Rationale:_ Event-horizon generates its `Effect!T` forms from these
direct-style operations, so a second, effect-shaped backend interface is never
needed ([DV2](./decisions.md#dv2-direct-style-concept-not-effect-descriptions)).

<a id="vfb3-the-whole-path-resolver"></a>
**VFB3: The whole-path resolver.** A backend **may** declare
`bool wholePathFor(ResolvePolicy)` and a matching `resolveWhole`. `openRoot`
**must** call `wholePathFor` once and record the answer as the root's
`resolution`, and the backend **must** state the root's `mountCheck` at the
same time ([`VFR2`](./SPEC.md#vfr2-the-root-reports-its-resolver)). On a root
whose resolution is `kernelWholePath`, a walk calls only `resolveWhole`; on
one whose resolution is `componentWalk`, only the single-name primitives.

<a id="vfb4-the-blocking-backend"></a>
**VFB4: The blocking backend.** `BlockingVfs` **must** perform each operation
with one blocking system call relative to the parent handle: the `*at` family
on POSIX, and `NtCreateFile` or `NtOpenFile` with `RootDirectory`, plus
`NtSetInformationFile`, on Windows. On Windows it opens directory handles with
`FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE`, so a directory can be
deleted through its own handle.

_Rationale:_ Because this interface never re-resolves a path, an ancestor's
rename does no harm, so delete sharing can stay on
([DV14](./decisions.md#dv14-windows-directory-handles-allow-delete-sharing)).

<a id="vfb5-the-asynchronous-backend"></a>
**VFB5: The asynchronous backend.** `RingVfs` **must** produce results
identical to `BlockingVfs` for every operation. On Linux it submits a ring
operation wherever the kernel has one (`openat2`, `statx`, `mkdirat`,
`unlinkat`, `renameat`, `symlinkat`) and runs listing and `readlinkat` through
`BlockingVfs` on the blocking pool. On macOS and Windows it runs every
operation through `BlockingVfs` on the blocking pool. Event-horizon makes it
the `fs` member of its capability row on every loop backend
([event-horizon §10.5](../../event-horizon/SPEC.md#_10-5-the-file-system)).

<a id="vfb6-the-blocking-package-has-no-loop"></a>
**VFB6: The blocking package has no loop.** `sparkles:event-horizon-sys`
**must not** depend on `sparkles:event-horizon` or any event-loop module. It
**may** hold bindings to a kernel interface that carry no loop, such as the
`io_uring` binding `sparkles.event_horizon.sys.uring`.

_Rationale:_ Test fixtures in every package's test build depend on the
blocking backend, and must not pull the loop's platform arms into each of them
([DV1](./decisions.md#dv1-the-vocabulary-lives-in-base-syscalls-live-in-event-horizon)).
A binding is the same layer as the system-call declarations the package
already holds: declarations and thin wrappers, with no scheduler, no completion
dispatch and no dependency of its own. Housing it costs a test build compile
time, not the loop.

<a id="vfb7-mapping"></a>
**VFB7: Mapping.** A backend **may** offer mapping: a `Mapping` type and
`map(handle)` returning `IoResult!Mapping`, whose `bytes` and destructor
[`VFO11`](./SPEC.md#vfo11-mapping) describes; `hasMap!V` is true exactly then.
`BlockingVfs` **must** offer it: on POSIX by `fstat` and `mmap` with
`PROT_READ` and `MAP_PRIVATE`, unmapped with `munmap`; on Windows by
`CreateFileMappingW` with `PAGE_READONLY` and `MapViewOfFile` with
`FILE_MAP_READ` over the file's handle, unmapped with `UnmapViewOfFile`. A
file larger than the address space fails with `other` and the context
`"file too large to map"`. `RingVfs` offers it by calling `BlockingVfs`
inline, as a mapping has no ring operation and does not wait on the file's
contents.

<a id="vfb8-atomic-commit-primitives"></a>
**VFB8: Atomic commit primitives.** A backend **may** offer
`renameNoReplaceAt(dir, name, dstDir, dstName)`, a rename that fails with
`exists` if `dstName` is taken and with `unsupported` where the platform or
file system cannot refuse to replace; `linkAt(dir, name, dstDir, dstName)`, a
hard link to the entry itself, failing with `exists` if `dstName` is taken;
and `setPermissions(file, bits)`, which sets an open file's or an open
directory's permission bits exactly (the `File` and `Dir` handles each offer
it, a `File` opened for reading included, as is `File.sync`; on macOS a flush is `F_FULLFSYNC`, since plain
`fsync` there stops at the drive's cache, and a file system that refuses it
fails the flush). `hasRenameNoReplace!V`, `hasLinkAt!V` and `hasSetPermissions!V` are
true exactly then; [`VFO9`](./SPEC.md#vfo9-atomic-write) chooses its commit by
them. On POSIX `BlockingVfs` **must** offer all three: `renameat2` with
`RENAME_NOREPLACE` on Linux and `renameatx_np` with `RENAME_EXCL` on Darwin,
reporting `ENOSYS`, `EINVAL` and `ENOTSUP` as `unsupported`; `linkat` without
`AT_SYMLINK_FOLLOW`; and `fchmod`. On Windows it **must** offer
`renameNoReplaceAt`, a `FileRenameInformation` with `ReplaceIfExists` clear.
`RingVfs` offers what the `BlockingVfs` it wraps offers, on the pool.
`MemVfs` offers `renameNoReplaceAt` and `setPermissions`, which it records
as a `PosixMode` sharing; it has no hard links. A handle (`Dir`) offers
`renameNoReplaceAt` over the backend's, failing with `unsupported` on a
backend without it, so a caller that must never replace an entry, a
directory included, can ask for exactly that.

<a id="vfb9-directory-paths"></a>
**VFB9: Directory paths.** A backend **may** report the absolute path of a
directory it holds: `pathOf(dir, buffer)` writes it into `buffer` and returns
its length, failing with `nameTooLong` when it does not fit; `hasPathOf!V` is
true exactly then. The path is the one the operating system holds for the
handle, its links resolved, never the text a root was opened with, so a link
`symlinkTo` makes ([`VFO10`](./SPEC.md#vfo10-symbolic-link-targets)) names
where the capability points. `BlockingVfs` **must** offer it on Linux, by
`readlink` of `/proc/self/fd/<fd>`, and on macOS by `fcntl` with
`F_GETPATH`; on Windows it does not yet. `MemVfs` offers it, as `/` and the
directory's path from the tree's root, and counts it as a stat. `RingVfs`
offers it where `BlockingVfs` does, calling it inline: it reads no file.

<a id="vfb10-file-locks"></a>
**VFB10: File locks.** A backend **may** offer advisory whole-file locks:
`lockFile(file, kind, wait)` takes a shared or exclusive lock (`LockKind`) on
the file an open handle names, and `unlockFile(file)` drops it;
`hasFileLock!V` is true exactly then. A lock belongs to the open file: two
opens of one file conflict even in one process, a lock of the other kind on
the same handle converts it, and closing the handle drops it. Without `wait`,
a lock another open file holds in a conflicting kind fails with
`wouldBlock`. On POSIX `BlockingVfs` **must** offer it by `flock`, whose
locks belong to the open file description, so they are shared with every
descriptor duplicated from it, a forked child's included, and end when the
last of those closes. `RingVfs` offers it where `BlockingVfs` does, on the
pool. `MemVfs` offers it and never blocks: a waiting lock it cannot take
fails with `wouldBlock`. Windows does not yet offer it.

<a id="vfb11-file-system-identity"></a>
**VFB11: File-system identity.** A backend **may** report the file system an
open handle, of a directory or a file, is on: `fsInfo(handle)` gives an
`FsInfo`, its kernel-reported `FsType` and whether the handle names the root
of a mount, a bind mount of a file or of a directory of the same file system
included (`mountRoot`, meaningful when `mountRootKnown`); `hasFsInfo!V` is
true exactly then. On Linux `BlockingVfs` **must** offer it from `fstatfs`'s
magic number, which ext2, ext3 and ext4 share, and `statx`'s
`STATX_ATTR_MOUNT_ROOT` (Linux 5.8; `mountRootKnown` is false before it); on
macOS from `fstatfs`'s `f_fstypename`, and by comparing the path `F_GETPATH`
reports with `f_mntonname`. `RingVfs` offers it where `BlockingVfs` does,
inline. `MemVfs` offers it: each mount it makes is given a type (`tmpfs` by
default and for its own root), and a regular file can be mounted, as a bind
mount of one file makes it. Windows does not yet offer it. For a `tmpfs` it
also reports `inode64` (meaningful when `inode64Known`): on Linux from the
super block's options in `/proc/self/mountinfo`: Linux prints `inode64`
whenever the mount uses 64-bit inode numbers, and hides both `inode64` and
`inode32` only for a mount using 32-bit numbers where 64-bit is not the
build's default (`shmem_show_options`), so naming neither is a known
32-bit mount; unknown only when the mount cannot be found. It also reports
the mount's own type as the mount table lists it (`mountType`: `ext4`,
say, where the type says only the ext family). `MemVfs` mounts with
`inode64` unless told not to.

## 2. Native results

A native backend classifies every failure once, where the system call
returned it.

<a id="vfn1-kind-is-computed-once"></a>
**VFN1: Kind is computed once, at the backend.** A backend **must** set
`kind` from the native result before returning, and its kernel resolver and
the component walk **must** classify the same condition alike
([`VFE3`](./SPEC.md#vfe3-the-same-kind-from-either-resolver)).

<a id="vfn2-ambiguous-native-results"></a>
**VFN2: Ambiguous native results.** These native results **must** map as
stated, because each is ambiguous on its own:

| Native result                                                   | Context                                             | Kind                                                                                   |
| --------------------------------------------------------------- | --------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `ENOTDIR` or `ELOOP` from `openat(… O_NOFOLLOW \| O_DIRECTORY)` | the named entry is a symlink (checked by `fstatat`) | `symlinkRefused`                                                                       |
| same                                                            | the named entry is a non-directory                  | `notADirectory`                                                                        |
| `EMLINK` (FreeBSD), `EFTYPE` (NetBSD)                           | `O_NOFOLLOW` open of a symlink                      | `symlinkRefused`                                                                       |
| `EXDEV` from `openat2`                                          | `RESOLVE_NO_XDEV` set, no escape                    | `crossesMount`                                                                         |
| `EXDEV` from `openat2`                                          | otherwise                                           | `escapesRoot`                                                                          |
| `ELOOP` from `openat2` with `RESOLVE_NO_SYMLINKS`               | —                                                   | `symlinkRefused`                                                                       |
| `EBUSY`, `STATUS_SHARING_VIOLATION`                             | any                                                 | `busy`                                                                                 |
| `STATUS_REPARSE_POINT_ENCOUNTERED`                              | `OBJ_DONT_REPARSE` set                              | `symlinkRefused`                                                                       |
| `STATUS_DELETE_PENDING`                                         | any                                                 | `notFound`                                                                             |
| `STATUS_OBJECT_PATH_NOT_FOUND` from `OBJ_DONT_REPARSE`          | an intermediate may be a file                       | the kind of the first step that fails, found by stepping through with nothing returned |

To tell the two `EXDEV` rows apart, the backend re-issues the lookup with
`O_PATH` and without `RESOLVE_NO_XDEV`, then closes the result unused; it never
returns that handle.

_Rationale:_ Linux returns `ENOTDIR` for a symlinked intermediate opened with
`O_NOFOLLOW | O_DIRECTORY`
([`component-walk.d`](../../../research/safe-path-traversal/examples/component-walk.d)),
so the errno alone cannot tell a symlink from a file in the way.

## 3. Resolution in a native backend

These requirements provide the guarantees of
[SPEC.md § 8](./SPEC.md#_8-resolution-vfr) on real kernels.

<a id="vfn3-availability-is-cached-one-way"></a>
**VFN3: Availability is cached one way.** A backend **must** probe each
kernel resolver at most once per process, and cache only its absence, never
its presence. When a whole-path call fails and an immediate re-probe of the
same system call reports it unavailable (`ENOSYS` or `EPERM` on Linux,
`STATUS_INVALID_PARAMETER` for `OBJ_DONT_REPARSE`), the backend **must** mark
the resolver absent for the process and report `componentWalk` from then on
([`VFR5`](./SPEC.md#vfr5-at-most-one-change)).

<a id="vfn4-race-retries"></a>
**VFN4: Race retries.** On `EAGAIN` from `openat2` with `RESOLVE_BENEATH`, the
backend **must** issue the same call again, up to the
[race retry limit](./SPEC.md#_11-limits), and then fail with
`raceRetryExhausted` ([`VFR6`](./SPEC.md#vfr6-race-exhaustion-is-an-error)).

<a id="vfn5-platform-accelerators"></a>
**VFN5: Platform accelerators.** The blocking and asynchronous backends
**must** declare whole-path resolution exactly as follows, and use the
component walk otherwise:

| Platform    | Mechanism                                                                                                                                       | `wholePathFor(p)` is true when                             |
| ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| Linux ≥ 5.6 | `openat2` with `RESOLVE_BENEATH` and `RESOLVE_NO_MAGICLINKS` always; `RESOLVE_NO_SYMLINKS` under `none`; `RESOLVE_NO_XDEV` unless `crossMounts` | always                                                     |
| macOS       | `openat` with `O_NOFOLLOW_ANY`                                                                                                                  | `symlinks = none`, `dotDot = reject`, `crossMounts = true` |
| Windows     | `NtCreateFile` with `RootDirectory` and `OBJ_DONT_REPARSE`                                                                                      | `symlinks = none`, `dotDot = reject`                       |
| other POSIX | none                                                                                                                                            | never                                                      |

On Windows, `OBJ_DONT_REPARSE` also refuses NTFS volume mount points, which
are reparse points, so it satisfies `crossMounts = false`.

<a id="vfn6-the-mount-check"></a>
**VFN6: The mount check.** Under `crossMounts = false`, a Linux backend
**must** enforce [`VFP8`](./SPEC.md#vfp8-mount-boundaries) with
`RESOLVE_NO_XDEV` and report `mountCheck = kernel`. Elsewhere it **must**
compare the device of each opened directory with the device of its parent and
report `mountCheck = racy`, because a concurrent mount can land between the
open and the comparison. Under `crossMounts = true` it reports `none`.

<a id="vfn7-the-windows-component-walk"></a>
**VFN7: The Windows component walk.** Without `OBJ_DONT_REPARSE`, each step
**must** open one name with `RootDirectory` set to the parent handle and
`FILE_OPEN_REPARSE_POINT`, then read the attribute tag. A name-surrogate tag
(bit `0x20000000`, set for symbolic links and junctions) is a link for
[`VFP4`](./SPEC.md#vfp4-no-symlinks) and [`VFP5`](./SPEC.md#vfp5-beneath);
under `beneath` the backend reads the reparse buffer to obtain the target. Any
other tag is treated as the object it is attached to.

<a id="vfn8-windows-dot-dot"></a>
**VFN8: `..` on Windows.** Under `dotDot = inScope`, the Windows walk **must**
collapse `..` lexically against the preceding name before any lookup.

_Rationale:_ The NT object manager resolves `..` only when a symbolic link is
present ([Windows NT § dimension 3](../../../research/safe-path-traversal/windows-nt.md)).

## 4. Opening, listing and access

<a id="vfn9-no-follow"></a>
**VFN9: No-follow opens.** A backend **must** realise
[`VFO2`](./SPEC.md#vfo2-the-named-entry-is-never-followed) with `O_NOFOLLOW`
and `AT_SYMLINK_NOFOLLOW` on POSIX and `FILE_OPEN_REPARSE_POINT` on Windows.

<a id="vfn10-listing-through-a-fresh-handle"></a>
**VFN10: Listing through a fresh handle.** To list a directory, a backend
**must** open `.` relative to its handle and read entries from that new
handle. It **must not** duplicate the directory's own descriptor
([`VFO7`](./SPEC.md#vfo7-listing)).

_Rationale:_ `fdopendir` takes ownership of a file description, and a
duplicate would share its offset with the directory handle
([rustix § `Dir`](../../../research/safe-path-traversal/rustix.md#dir-iterating-from-an-fd)).

<a id="vfn11-rights-reach-the-os"></a>
**VFN11: Rights reach the OS.** A backend **must not** open a handle with
more operating-system access than its rights need. On Windows the rights map
to the handle's access mask: `lookup` to `FILE_TRAVERSE`, `list` to
`FILE_LIST_DIRECTORY`, `read` and `write` to the data rights, and `remove` to
`DELETE` on the child. Every handle keeps `FILE_READ_ATTRIBUTES` and
`SYNCHRONIZE` whatever its rights, because the backend reads a handle's
attributes to refuse a link ([`VFN2`](#vfn2-ambiguous-native-results)). A
directory **must** be opened with that mask, not opened wider and narrowed,
so that a directory whose access control grants traversal but not listing
still opens as a `lookup` handle. An attenuated borrow
([`VFH5`](./SPEC.md#vfh5-attenuation-only)) opens nothing and shares its owner's
handle, so its operating-system access is its owner's. On POSIX, directories are opened
read-only, and a file opens with `O_WRONLY` or `O_RDWR` only when `write` is
present.

<a id="vfn12-sharing-on-each-platform"></a>
**VFN12: Sharing on each platform.** A POSIX backend **must** pass the mode of
[`VFO5`](./SPEC.md#vfo5-sharing-of-created-entries) to the creating system
call and leave the umask alone. A Windows backend **must** create a `Shared()`
entry with no security descriptor, so it inherits its parent's access control,
and an `OwnerOnly()` entry with a security descriptor whose protected access
control list grants access to the creating user's token owner only. The
Windows backend has no `PosixMode` form.

<a id="vfn14-intermediate-directories-are-opened-for-search"></a>
**VFN14: Intermediate directories are opened for search.** A native backend
**should** provide `openSearchAt(dir, name)`, which opens a directory without
following it and with only the access needed to look up entries in it:
`O_PATH` on Linux, `O_SEARCH` on macOS and FreeBSD, and `FILE_TRAVERSE` on
Windows. When it does, the component walk **must** open every directory it
passes through with it and open the directory it returns with `reopen`, so a
walk needs search permission on intermediate directories, as the kernel
resolver does ([`VFR1`](./SPEC.md#vfr1-two-resolvers-one-result)). A backend
without it uses `openDirAt` throughout.

_Rationale:_ Otherwise a directory the program may search but not read stops
the component walk and not the kernel resolver
([DV28](./decisions.md#dv28-intermediate-directories-are-opened-for-search-was-o5)).

## 5. Deletion on Windows

<a id="vfn13-windows-deletion"></a>
**VFN13: Windows deletion.** A Windows backend **must** delete through the
entry's own handle with `FILE_DISPOSITION_INFORMATION_EX` and
`POSIX_SEMANTICS | IGNORE_READONLY_ATTRIBUTE`. On
`STATUS_INVALID_PARAMETER`, `STATUS_NOT_SUPPORTED` or
`STATUS_INVALID_INFO_CLASS` it **must** fall back to clearing the read-only
attribute and setting the classic disposition. A sharing violation or a
not-empty directory is retried up to the
[Windows delete retry limit](./SPEC.md#_11-limits), then reported as `busy`
or `notEmpty`.

_Rationale:_ This is the remover that fixed Rust's CVE-2022-21658
([Rust std § Windows](../../../research/safe-path-traversal/rust-std.md#windows-ntopenfile-relative-to-a-parent-handle)).

## 6. The in-memory backend (`VFM`)

`MemVfs`, in `sparkles.base.vfs.mem`, is a supported backend and not a test
double. It also makes races reproducible: the scenarios of
[testing.md § oracle 2](./testing.md#oracle-2-scripted-races) run on it.

<a id="vfm1-what-it-models"></a>
**VFM1: What it models.** `MemVfs` **must** model directories, regular files
with contents and an executable bit, symbolic links with opaque targets, a
settable modification time, a device id per subtree for mount boundaries,
and the file locks of [`VFB10`](#vfb10-file-locks), one open file per handle.
It **must not** model permissions beyond [`VFM5`](#vfm5-sharing-is-recorded),
hard links, reparse tags or case-insensitive names; a scenario that needs one
of those runs on a native backend.

<a id="vfm2-call-counter"></a>
**VFM2: Call counter.** `MemVfs` **must** count every backend call by
`OpKind`. The count is how a test shows that a refusal happened before any
backend call ([`VFP3`](./SPEC.md#vfp3-path-syntax),
[`VFP6`](./SPEC.md#vfp6-reject-dot-dot), [`VFO1`](./SPEC.md#vfo1-names)).

<a id="vfm3-interleaving-hook"></a>
**VFM3: Interleaving hook.** `MemVfs` **must** accept a scripted callback that
runs between two backend calls, receives the index of the call about to run,
and may change the tree: rename, replace an entry with a symbolic link,
remove, or mount. The hook makes a race a repeatable scenario on every
platform. It does not show that real concurrent interleavings are safe; the
native backends remain the evidence for that.

<a id="vfm4-arena"></a>
**VFM4: Arena.** `MemVfs` **must** allocate its nodes from a caller-supplied
arena and never from the GC. A full arena fails the operation with `other`
and the context `"arena exhausted"`, and leaves the tree unchanged.

<a id="vfm5-sharing-is-recorded"></a>
**VFM5: Sharing is recorded.** `MemVfs` **must** record the sharing each entry
was created with ([`VFO5`](./SPEC.md#vfo5-sharing-of-created-entries)) and
report it through its test inspection interface. Under `version (Posix)` its
`Stat` reports the mode bits that sharing implies, with no umask applied.

<a id="vfm6-mapping"></a>
**VFM6: Mapping.** `MemVfs` **must** offer mapping
([`VFB7`](#vfb7-mapping)) by copying the file's contents into storage the
`Mapping` owns, from the process heap and not its arena, so a later write to
the file leaves the mapping unchanged, and it counts the call as a read.

<a id="vfm7-processes"></a>
**VFM7: Processes.** `MemVfs` **must** model processes as far as file locks
([`VFB10`](#vfb10-file-locks)) depend on them: every handle belongs to the
process current when it was opened (`process`, 0 by default), and each open
makes an open file. `fork(parent)` gives a new process a copy of each of the
parent's handles naming the same open file, as a fork without `exec` does,
and `inherited` names the child's copy of a handle; `exit(p)` closes every
handle of `p`, as the kernel does at a process's death. A lock belongs to
the open file and ends when its last handle closes, so a forked child that
outlives its parent keeps the parent's locks, and an unlock through either
copy drops it. A file offset stays with each handle, unlike POSIX, which
shares it with the open file; no test yet depends on that.

<a id="vfm8-crash-images"></a>
**VFM8: Crash images.** `MemVfs` **must** be able to build the tree a reboot
could find. After `startCrashLog`, which takes the tree as it stands as
durable, it records each change: one backend call or tree edit, a rename
being one change kept whole or not at all, and a write a change of its own:
the bytes it wrote and where. A write that did not grow the file sets no
length, so an image that keeps it without an earlier write that grew the
file has the older length, and none of its bytes past that length; a write
that grew the file extends it to at least its end; a truncation, or a file
written whole, sets the length. An entry's removal
names what it removed, and replay removes only that. A file's execute bit
is part of its creation. `sync` of a file makes its contents durable; of a
directory, the entries added to and removed from it, so a new directory's
own entry is durable only once its parent is flushed. `unflushedChanges`
counts the rest, and `buildCrashImage(target, keep, fate)` replays into a
fresh backend every durable change and each unflushed one `keep` accepts, in
order, each unflushed write landing on its own byte range whole, cut short
or as zeros (`WriteFate`), one fate for every write or one per change.
So a test can build an image in which a later change reached the disk and
an earlier one did not, as real storage allows until a flush orders them.
A kept change, durable or chosen, keeps the earlier changes it depends on,
whole, as a journalling file system commits a change's predecessors first:
the change that freed the name it links (a rename that freed it puts its
entry at its new name), the changes that took a removed directory's entries
out (`rmdir` removes only an empty directory), and the change that took a
moved directory's destination out from beneath it. A kept rename also keeps
what makes its destination reachable, recursively: an entry whose old name
the image drops must not lose its new one too (store memory model, A7).
So does a change kept only because another needs it. Replay starts again
from the beginning each time it keeps a change more. A link that is neither
may land in a directory the image does not reach, and be lost, as a new
entry is until its parent is flushed; a link into a directory that no kept
change makes reachable is skipped. `keep` and `fate` are asked once per
unflushed change, before replay, however often it starts again.
`buildCrashImage` returns false, and `crashImageRefusal` says why, when no
image exists (`inconsistent`: a change it needs cannot be found) or when the
target's arena ran out (`arena`: give it larger arenas); a test treats an
`inconsistent` subset as no image and skips it, an image refused with no
unflushed change kept is a model error, and a test that needs an image
asserts that `buildCrashImage` built it. An entry the image does not keep,
or keeps only where nothing reaches it, takes no node of `target`, flushed
contents included (they land when a kept change first names their node),
and a removed one gives its node back, but not its bytes: a file's landed
contents grow by doubling, so the bytes an image needs grow with every file
it lands, removed ones included, and a log that writes and removes many
files needs a byte arena as large as all of them. A symbolic link and its
target are one change, and a link the image makes for a later kept change
(a rename of it) has its target too. A tree edit's namespace change and
the contents it writes are separate changes: `writeFile` can be kept with an
empty file. Some images go further than
a journalling file system would: a later write can land without an earlier
one in the same block, and a write after an unkept truncation lands on the
older bytes. Those only make a test fail that a real file system would
pass, never the reverse. Two limits go the other way, so a test must not
lean on them: a write's fate keeps its head or nothing, never its tail
without its head, though writeback can land a later page first; and a tree
edit (VFM3's `writeFile`, `mkdirs`, `rename`, `remove`) is one change even
when it touches several directories, so a flush of one makes the others'
entries durable too. A test acting out a participant whose intermediate
durability matters uses the backend calls, one change each.
A crash image can log and crash again: what it creates never takes the
log identity of an entry it recovered. Contents, entries and the execute
bit at creation are modelled; later mode changes, times and sharing are
not.

**VFM9: Injected faults.** `MemVfs` **must** let a test make a chosen call
fail. `injectFault(Fault)` arms a fault, eight at most, and `clearFaults`
disarms them all. A fault names an operation and, optionally, the entry the
call names (an `…At` call's name, or the entry a handle's call opened); of
the calls it matches it lets `skip` pass, fails the next `times` (every one
when `times` is 0) with the error kind and errno it gives, and lets the rest
pass. A failing call changes nothing. A write can instead be made short: it
writes only its first `shortTo` bytes and reports that count. A failing
`sync` of a file with `loseWrites` loses for good the unflushed writes it
carried: no later flush makes them durable, so a later `sync` that succeeds,
as the kernel's can after reporting a lost write once, does not bring them
back into a crash image (VFM8). On a directory `loseWrites` does nothing:
the store's fault model treats a failed metadata flush as ending further
metadata changes (store memory model, A7). `refuseChanges(true)` models that
end: until it is turned off, every call that would change the tree or a
file (an open for writing, a creation, removal, rename, write, flush or
permission change) fails with `EROFS` and changes nothing, before any armed
fault is consulted, and so do the tree edits a hook uses to act out another
participant (VFM3: `writeFile`, `rename`, `remove`, `mkdirs`, `symlink`,
`setMtime`, which return false). Reading, listing, locking and closing
still work.
