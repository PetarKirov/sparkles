# Response to review 8

How the revised specification answers each finding of
[review 8](./review-8-claude.md), a fresh Claude review of `195a8b01c` made
while codex was at its usage limit. Each schedule was traced against the text
before it was accepted; the `tmpfs` claims of finding 8 were checked against
the Linux source (`mm/shmem.c`: `shmem_reserve_inode` wraps 32-bit inode
numbers, and `shmem_show_options` shows `inode64` exactly when 64-bit ones are
in use).

The review found no blocker. All eleven findings are accepted.

| #   | Finding (short)                                                   | Disposition        | Where and how                                                                                                                                                                                                                                                                                                                                                                                               |
| --- | ----------------------------------------------------------------- | ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | Selector removal misses a record written after its listing        | fixed              | ST21: every key from either listing is decided under the remover's own mark, rereading both `results/<key>` and `records/<key>` there; the rationale is now the mark argument (an evictor writes a record only under a mark the remover's scan sees, or after a scan that sees the remover's mark). Any skipped key is reported and the removal does not report success. ST21's test covers both schedules. |
| 2   | "Stop writing" contradicts the cleanup other rules require        | fixed              | ST31: after a failed directory flush the owner makes no further durable change (publication, digest record, condemnation, move, `retiring/` entry, token), but still removes its marks and lease files, withdraws or keeps holds, puts `eviction-due` back before dropping its claim, and closes as ST34 says. ST31's test: another owner can then look the key up and evict.                               |
| 3   | §6's ST18 row asserts the unsafe pre-review-6 order               | fixed              | The row now lists ST18's order and asserts the announcement completes before the scan opens `journals/`; it adds an evicted key, a condemned generation, and the third abort end.                                                                                                                                                                                                                           |
| 4   | ST18's order omits ST21's and ST25's steps; an absent key fails   | fixed              | ST18's order now includes the `retiring/` entry and token (in every abort end once created), an inspection before settlement, condemnation removal after moving a condemned generation, and goes on to install when the inspection is `absent`. The scan skips on another owner's hold as well as its mark.                                                                                                 |
| 5   | `MemVfs` cannot inject the faults §6's tests need                 | fixed (spec)       | §6 now lists six prerequisites, adding fault injection and a store seam for the fork epoch and process id. Backends VFM9 specifies the injection: a scripted failure per call with error kind and errno, short writes, and a `sync` failure that loses its writes for good. Implementing VFM9 is new groundwork, not yet done.                                                                              |
| 6   | Typed sampling verdict lacks missing or short outputs; stale text | fixed              | BGS12: the verdict is ST16's outcome for what was read (`hit`, `corrupt` for a mismatch or a missing, short or wrong-kind output, `unreadable`); `corrupt` is condemned at once. The fallback sentence now says the action's lookup misses on the condemnation.                                                                                                                                             |
| 7   | Fork detector: check-before-count window; per-thread under fibers | fixed              | ST36: the count is per execution context (a fiber where store operations run on fibers), incremented before the fork check and decremented after the last effect; a fork from a context inside an operation produces a child that exits at once. ST36's test adds a fork from one fiber while another is parked inside an operation.                                                                        |
| 8   | A5 covers only directories; `tmpfs` `inode32` wraps               | fixed              | A5 covers any open handle. ST32 allows `tmpfs` only with `inode64`, which the kernel shows in the mount options exactly when it is in use. The file-system identity query (VFB11) does not report it yet; that is layout-7 work.                                                                                                                                                                            |
| 9   | "Abandon" conflicts with ST6 and ST9; record temp files unplaced  | fixed              | ST31: the owner removes an abandoned entry itself, or returns a publication's outputs (ST9) and never publishes that entry. ST35: records are written under `staging/` as `<name>-<owner>-<n>`, which ST6 reclaims for a dead owner.                                                                                                                                                                        |
| 10  | Another owner's retry sees a successful flush that proves nothing | fixed (assumption) | A7 now states that a failed metadata flush leaves the file system refusing further metadata changes (a journal abort), so no process later sees a flush succeed over the lost change; a file system that carries on is outside the fault model. This is assumed, not tested.                                                                                                                                |
| 11  | Editorial drift                                                   | fixed              | BGS13 follows ST18 and excludes only another live owner's lease; ST23's citation is fixed; A4 names ST3's failed registration; §5 adds that nothing but the store closes or unlocks an owner descriptor in any process sharing its table; ST25 removes `.condemned-unidentified` by ST24's rule.                                                                                                            |

## Notes on the review's other observations

The review notes that `WriteFate.cut` keeps a prefix only, and that the crash
model can keep a later metadata change without an earlier one, which a
journalling file system never does. Both are kept: ST35's digests catch torn
records, and the extra pessimism can only report an image no real file
system builds, which a failing test's triage would find.

## What stays open

- VFM9 (fault injection) and the store's fork seam are specified but not
  implemented; most of §6's failure rows need them.
- From earlier reviews: A3 and A6 on real file systems, btrfs's durability
  of a directory's own entry, the D runtime in a forked child, and D3's cost.
- Codex review 9 is queued for when its limit resets, on this revision;
  codex remains the
  gate.
