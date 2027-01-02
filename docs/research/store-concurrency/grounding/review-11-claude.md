# Review 11 of the store memory model (Claude, Opus 5.5, fresh context)

Reviewed commit `02a295cc7` (after review 10). Codex, the gate reviewer, hit
its usage limit partway through its run on this commit, before reporting,
so an independent Claude reviewer with no prior context reviewed the same
commit, told to check review 10's responses and to look hardest at the last
revision. Its report is kept as it was given; codex reviews the result next
(review 12).

---

I found no blocker. I found three major problems, all in the latest revision.

- **macOS has no wipe-on-fork marker.** ST36 and `fork_guard.d` both say macOS has one, and it does not. The code falls back safely to the epoch and process id, but the platform list is wrong.
- **ST8's writeback precondition has a hole.** It says only another process's flush can hide a failed writeback. Linux also loses the error when the file's inode is evicted from memory.
- **BGA9's low-space test misses the usual out-of-space cases.** The most likely miss comes from the run's own full-disk eviction, which frees space before the check runs.

Everything else is minor. Of review 10's eleven findings, I consider six closed, and five partly closed (1, 2, 3, 6, 9). Fixes for 7 and 11 also leave caveats (in finding 6 below, and A5's `inode64` check is still deferred).

## Findings

**1. Major: ST36 claims a wipe-on-fork marker on macOS, and macOS has none.**

- **Where:** memory-model.md:251–256 lists "`minherit` with `VM_INHERIT_ZERO` on macOS", and line 261 says the marker alone suffices where available. fork_guard.d:13–17 says the same, and the Darwin branch (lines 153–158) uses `enum VM_INHERIT_ZERO = 3`.
- **Evidence:** in xnu, `osfmk/mach/vm_inherit.h:85–91` stops at `VM_INHERIT_DONATE_COPY` (3), and `VM_INHERIT_LAST_VALID` is `VM_INHERIT_NONE` (2). `vm_sanitize_inherit` (`osfmk/vm/vm_sanitize.c:831`) rejects any value above 2, so `minherit` returns `EINVAL`.
- **Effect:** `wiped` is false and `markerSupported()` is false on every Mac. The code is still safe because it falls back to the epoch and process id. But the spec, the code comment and the review response ("fixed (code and spec)") all claim macOS protection that does not exist. §5's caller obligation for "a platform without wipe-on-fork" (lines 1175–1177) silently applies to macOS, and readers are told it does not. FreeBSD is correct: `INHERIT_ZERO` is 3 in `sys/sys/mman.h:45`, and druntime declares `minherit` on both platforms. The response itself says those branches were never compiled.
- **Fix:** remove macOS from the list. State that macOS relies on the epoch and process id, and why that is adequate there (no PID namespaces, and libc's `fork` runs handlers). Add a per-platform test asserting `markerSupported`.

**2. Major: ST8's precondition misses writeback errors lost when the inode is evicted.**

- **Where:** memory-model.md:360–374 says "no other process flushes an output", and that the publisher's own later flush is otherwise reliable.
- **Schedule:**
  1. A compiler writes `a.o` and exits; no descriptor stays open.
  2. Writeback fails with `EIO`. The error goes into `mapping->wb_err` and the superblock's `s_wb_err` (`include/linux/pagemap.h:54–64`). The page stays clean and up to date in cache.
  3. The graph hashes the cached bytes.
  4. Under memory pressure the dentry and inode are reclaimed. `inode_lru_isolate` has no check for an unseen error.
  5. The publisher opens the file. A new inode is set up with `mapping->wb_err = 0` (`fs/inode.c:185`), so its `fsync` succeeds.
  6. The on-disk bytes now differ from the recorded digest. Readers see this at once, not only after a reboot.
- No other process is involved, so the precondition holds and the guarantee still fails. This is the gap review 10's finding 2 was about, reached by a path the new text excludes.
- **Fix, any of:**
  - Sample the superblock-level error before the action starts (a descriptor opened on the output file system) and call `syncfs` on it before publishing. `fs/sync.c:175` reports any superblock error since that open. This is conservative and costs a whole-file-system flush; weigh that against D3.
  - Hash and flush through one descriptor opened right after the action exits. This narrows the window but does not close it.
  - State inode eviction as an accepted residue that only the sampled rehash catches.

**3. Major: BGA9 and D65's free-space test misses the usual out-of-space failures, and its threshold is undefined.**

- **Where:** SPEC.md:580–591 and decisions.md:1968–2002.
- **The threshold:** "the store's eviction low-water mark" is defined nowhere. BGS5 has 90 % size bounds, and the only free-space thresholds are CIC23's reserve and floor (`run_resources.d:193–198`).
- **Schedules where a full-disk failure is cached:**
  1. A compile fails with `ENOSPC`. The run's full-disk eviction (SPEC.md:1083–1090, which exists to "restore" the reserve) runs at the same time and frees space before the compiler exits. The check "right after it exits" sees enough space, and the failure is cached. This is the normal sequence, not a contrived one.
  2. The compiler's temporary files live on a different file system (`TMPDIR` on tmpfs) that fills up, so the output file system looks healthy.
  3. `EDQUOT`, inode exhaustion, or btrfs running out of metadata space while free bytes remain.
  4. A linker deletes its multi-GiB partial output before exiting.
- **Fix:**
  - Define the threshold, presumably CIC23's reserve.
  - Do not cache a failure if any full-disk eviction or reserve breach happened during the action's lifetime: record a counter at start and compare it at exit.
  - Include the file system of the action's temporary directory.
  - Or adopt D65's option (b) for failures.

**4. Minor: BGS6's checks on a published entry do not match the ST16 test row.**

- SPEC.md:1170–1172 checks a published entry only for "every file its action declares". The new declared-tree and out-of-declaration checks (lines 1176–1189) apply to digest records only.
- memory-model.md:1289 (the ST16 row) expects a missing declared tree and an undeclared file to be rejected "from the published generation" as well. Taken literally, the rule allows an implementation that fails that test.
- **Fix:** apply the same declaration checks to the record of a published entry.

**5. Minor: ST23's process-lifetime refusal is not consulted by inspection.**

- **Where:** memory-model.md:817–831 and 693–704.
- **Schedule:** the finder's condemnation fails, and a later eviction in the same process inspects G. Inspection is a borrow that checks only condemnation files (ST15 step 4), so it reports `valid`. The eviction then writes a digest record from G's record (ST21:725–728) and moves G. Lookups in every process, the finder's included, are then served by that record. ST21's rationale says this must never happen for a known-corrupt result.
- **Also:** a lookup that short-circuits on the refused set may never retry the condemnation, which ST23 says "a later detection retries". In a long-lived process the condemnation may then never be written.
- **Fix:** inspection reports `condemned` for a generation in the process's refused set, and a refused lookup retries the condemnation.

**6. Minor: VFM8's refusal of inconsistent replays can refuse the image with no unflushed changes kept, and §6 does not say what a refused image means.**

- **Where:** mem.d:1312–1318.
- **Schedule:**
  1. `unlinkAt(results, "K")`, the first change, left unflushed.
  2. `renameNoReplaceAt(staging/B → results/K)`, the second change.
  3. `sync` of the `staging` directory. This marks the second change's unlink flushed, so `groupDurable` makes the whole rename durable.
  4. `buildCrashImage(keep: none)` links B at K, finds A still there, and returns false.
- No choice of `keep` without the first change builds an image, including the most important one.
- memory-model.md:1262–1265 and backends.md:413–416 do not say whether a false result is skipped or fails the test.
- **Fix:** when a durable link needs an earlier change to have freed its name, treat that change as durable too. Otherwise, state that the harness skips refused subsets and that refusing the image with no unflushed changes kept is a model error.

**7. Minor: MemVfs `refuseChanges` misses opens that create or truncate with read access.**

- mem.d:306 refuses only `mode.access != Access.read`. The diff removed the refusal checks inside the create branch (attach, lines 316–321) and the truncate branch (lines 331–336).
- `OpenMode(Access.read, Disposition.createNew)` or `createOrTruncate` can be built (types.d:267–306), and it now creates or truncates a file while changes are refused.
- **Fix:** refuse when `mode.access != Access.read || mode.creates`.

**8. Minor: `randomMarker` loops forever if `getrandom` fails.**

- fork_guard.d:107–113 retries until 8 bytes arrive, ignoring negative returns. A seccomp filter that returns `ENOSYS` or `EPERM` for `getrandom` makes the first store operation spin at full CPU.
- **Fix:** retry only on `EINTR`. Otherwise fall back to another value source; any value that differs from the parent's will do.

**9. Minor, wording and tests:**

- ST30 (memory-model.md:944–947) still says the lock is released when the last reference to the open file description goes. Since ST34's `LOCK_UN`, that is true only for an owner that dies without closing.
- §6's preamble (lines 1252–1254) lists a seam for the epoch and process id but not the marker.
- In `store.forkGuard.ST36.handlerlessFork` (fork_guard.d:259–265), an unsupported architecture returns early and an old kernel fails an assert. AGENTS.md asks for `skipTest` in both cases.

## Disposition of review 10

| #   | Disposition                                                                                                                                    | Why                                                                                                                                                                                                                                                                                                                       |
| --- | ---------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | **Partly closed**                                                                                                                              | Closed on Linux: the `MADV_WIPEONFORK` page is not copied into a child at fork, and the code compares all three identity fields, so any one differing refuses. Closed on FreeBSD, untested. Not on macOS (finding 1), where the three-process lineage remains a caller precondition, despite the response saying "fixed". |
| 2   | **Partly closed**                                                                                                                              | Other processes' flushes are now excluded, and the `sync` claim checks out (`filemap_fdatawait_keep_errors`). Inode eviction is not covered (finding 2).                                                                                                                                                                  |
| 3   | **Partly closed**                                                                                                                              | Provisional rule, open as D65. The threshold is undefined, and the common schedules still cache the failure (finding 3).                                                                                                                                                                                                  |
| 4   | **Closed**                                                                                                                                     | ST31's precedence covers the ends ST18 prescribes. ST18:642–646 keeps the `retiring/` entry and the condemnation. ST34's `LOCK_UN` ends a forked child's copy of the lock. Both schedules are now §6 rows.                                                                                                                |
| 5   | **Closed** for the stated schedules (second run, second store value, adoption, through BGS12 and ST24). The inspection gap is finding 5 above. |                                                                                                                                                                                                                                                                                                                           |
| 6   | **Partly closed**                                                                                                                              | The digest-record rule is defined. The rule for a published entry is inconsistent with the test row (finding 4).                                                                                                                                                                                                          |
| 7   | **Closed** for codex's schedule, with the caveat in finding 6.                                                                                 |                                                                                                                                                                                                                                                                                                                           |
| 8   | **Closed**                                                                                                                                     | `grew` is recorded; a write that did not grow the file sets no length and drops bytes past the recovered length (mem.d:845–849, 1513–1515, `landContent`).                                                                                                                                                                |
| 9   | **Mostly closed**                                                                                                                              | Refusal now comes before an armed fault in `sync` and `write`, and the tree edits a hook uses return false. New gap: finding 7.                                                                                                                                                                                           |
| 10  | **Closed**                                                                                                                                     | The ST21 row and rationale (lines 787–791, 1294) allow that schedule, and the oracle (1346–1349) is stated over the end state.                                                                                                                                                                                            |
| 11  | **Partly closed**                                                                                                                              | Device: `keptDevice` is set in `detach` and used in `deviceOf`; correct for `removeSubtree`, which detaches children first. `inode64`: openly deferred to layout 7 (row ST32).                                                                                                                                            |

## Checked and found correct

- §5's two-case argument still holds after the new close order (unlock, then close) and the emergency-close path. Operations drain before the unlock, so no collector acts after its owner is judged dead.
- The ST21 certify and skip conditions agree with BGS5. I traced a retirement entry created after the prune's listing (it certifies T0, then the token changes) and one present during the scan (no certificate).
- Leaving a condemnation behind after a failed flush is safe. A stale one names an id no longer at the key and is ignored, and a kept, flushed one guards against the moved generation reappearing after a crash.
- `fork_guard.d`:
  - The CAS-based lazy draw is thread-safe.
  - `madvise` failing leaves the marker at 0, and the epoch and process id still apply.
  - The child handler is a lock-free atomic increment, and the child's checks make only system calls that are safe after a fork.
  - A `vfork` or `CLONE_VM` child shares the marker but is still caught by its process id.
  - A module constructor registers the handler before `main`.
- The Linux claims check out against `7d2a07b76933`: `sync_file_range` and `msync` consume the error (`fs/sync.c:292,311`, `mm/filemap.c:588–593`), `syncfs` touches only the superblock-level error, and `LOCK_UN` acts on the shared open file description.
- The VFM8 crash-log grouping (a replacing rename's three records share one group) and the `lose` and `flushed` bookkeeping are correct.

## Not verified

- Behaviour under emulators or sandboxes that may accept `MADV_WIPEONFORK` without honouring it (older qemu-user, gVisor).
- Whether glibc 2.41's vDSO `getrandom` can deadlock in a raw-`clone` child on a thread's first call.
- FreeBSD `arc4random_buf` in a forked child.
- Whether the FreeBSD and Darwin branches compile.
- Real PID-namespace lineages.

I edited nothing and ran no builds or tests.
