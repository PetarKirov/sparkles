# Response to review 11

How the revision answers each finding of [review 11](./review-11-claude.md),
a fresh Claude review of `02a295cc7` made while codex was at its usage
limit. The macOS claim was checked against xnu's `osfmk/mach/vm_inherit.h`
(no value zeroes a page; 3 is `VM_INHERIT_DONATE_COPY`), and the inode
claim against Linux's `fs/inode.c` (a new inode's mapping starts with
`wb_err = 0`).

The review found no blocker. All nine findings are accepted; finding 2 is
closed by stating a residue and an open question, not by protocol.

| #   | Finding (short)                                               | Disposition                     | Where and how                                                                                                                                                                                                                                                                                                                                                                                                                   |
| --- | ------------------------------------------------------------- | ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | macOS has no wipe-on-fork                                     | fixed (code and spec)           | ST36 lists Linux 4.14+ and FreeBSD only, and says macOS relies on the epoch and process id, which catch every fork through its C library (handlers run; no PID namespaces) and miss only a raw `fork` system call. The Darwin branch of `fork_guard.d`, which passed `VM_INHERIT_DONATE_COPY`'s value, is removed. Fixup to the fork-seam commit. A per-platform `markerSupported` test is not added: only Linux is built here. |
| 2   | A writeback error is forgotten when its inode is evicted      | accepted residue; open question | ST8 states the residue (from the action's exit to the publisher's flush) and what shows it (a sampled rehash, or a mismatch after a reboot). Open question 5 (§8) asks whether a `syncfs` per publication, through a descriptor opened before the action, is worth its cost, measured as D3 measures ST31.                                                                                                                      |
| 3   | BGA9's low-space check misses the usual cases; no threshold   | fixed                           | BGA9: a failed result is not published when its output or temporary directory's file system was below `ci`'s disk reserve (CIC23) at any of the run's samples from the action's start to just after its exit, or a full-disk eviction ran meanwhile. Quotas, inode or metadata exhaustion and I/O errors stay cached under D65 (d). D65's option (a) is restated, with why the first draft fell short.                          |
| 4   | Declaration checks apply to digest records only               | fixed                           | BGS6: the declaration checks are named, and a published entry's record must pass them too.                                                                                                                                                                                                                                                                                                                                      |
| 5   | Inspection ignores the process's refused generation           | fixed                           | ST23: the finder's inspections report a refused generation `condemned`, so its own eviction writes no digest record from it, and a lookup the refusal ends retries the condemnation.                                                                                                                                                                                                                                            |
| 6   | VFM8 refuses even the image with nothing unflushed kept       | fixed (code)                    | Fixup to VFM8: replaying a durable link applies the earlier logged removal of the entry holding its name, as a journal commits it first. VFM8 says a refused subset is no image and a test skips it, and that a refusal with nothing unflushed kept is a model error. Test `vfs.mem.VFM8.durableLinkKeepsTheRemovalBeforeIt`, the review's schedule, which failed before.                                                       |
| 7   | A creating or truncating open with read access is not refused | fixed (code)                    | Fixup to VFM9: any creating or truncating open is refused. Test `vfs.mem.VFM9.refusedCreateWithReadAccess`, which failed before.                                                                                                                                                                                                                                                                                                |
| 8   | `randomMarker` spins if `getrandom` fails                     | fixed (code)                    | Fixup to the fork seam: only `EINTR` is retried; otherwise the marker mixes in the monotonic clock and process id, which a descendant reads later than its ancestor drew.                                                                                                                                                                                                                                                       |
| 9   | Wording and a test                                            | fixed                           | ST30 says the lock goes at the close's unlock, or for a killed owner with the last reference. §6's prerequisite names the marker. The raw-clone test calls `skipTest` on an architecture without a clone number or a kernel without wipe-on-fork.                                                                                                                                                                               |

## Tests

- `dub test :base`: 1108 passed, 4 skipped (two new tests).
- `dub test :store`: 25 passed.
- Not run: other packages, `ci commits build-each`, macOS, FreeBSD and
  Windows.

## What stays open

- Codex (the gate) reviews this revision next, as review 12.
- D65 waits for the owner; open question 5 (`syncfs`) waits for D3's
  measurement.
- The reviewer's "not verified" list: emulators that accept
  `MADV_WIPEONFORK` without honouring it, a vDSO `getrandom` in a raw-clone
  child, FreeBSD's branches, and real PID-namespace lineages.
