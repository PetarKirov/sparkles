# Response to review 13

How the revision answers each finding of [review 13](./review-13-codex.md),
codex's review of `8b6c1a09e`. Each schedule was traced against the text or
the code before it was accepted. The build graph's use of `out/output.log`
for diagnostics was confirmed in `libs/build-graph/src/sparkles/build_graph/execute.d`
(the writer at the diagnostics spill, and the output listing that skips the
name). `putBlob` was checked against `libs/store/src/sparkles/store/store.d`
and `libs/base/src/sparkles/base/vfs/write.d`: it records the digest of the
caller's bytes, and `writeFileAtomicAt` syncs through the writing handle
before closing it.

Codex found no blocker. All eight findings are accepted. The revision also
folds in a gap that the
[three-view analysis](./correctness-three-views.md) found: the in-memory
hold set's synchronization. Finding 7 broke that analysis's proof of the
prune certificate, which is corrected with the specification.

| #   | Finding (short)                                                        | Disposition  | Where and how                                                                                                                                                                                                                                                                                                                                                                                                           |
| --- | ---------------------------------------------------------------------- | ------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | A concurrent refusal overtakes the digest lookup's early refusal check | fixed        | ST16: the refusal check comes last, after the absence and the record's identity check; refusals only accumulate, so a negative check there covers the absence. ST23: the refusal set is read and added to under one lock, before the corruption is reported. §6's ST23 row adds codex's two-thread schedule.                                                                                                            |
| 2   | Replay removes a directory that still holds an entry                   | fixed (code) | Fixup to VFM8: a replayed directory removal that is not half of a rename and still holds an entry forces the whole earlier change that took that entry out, and restarts; without one the subset is refused. A replayed link that would put a directory beneath itself is refused. Test `vfs.mem.VFM8.removedDirectoryKeepsWhatLeftIt`, codex's schedule, which failed before (`safe/A` missing).                       |
| 3   | Flushed contents of an unnamed file exhaust the image's nodes          | fixed (code) | Fixup to VFM8: a kept write to a node not yet in the image waits, and lands when a kept change first names the node, in log order; a node no kept change names takes no slot. Test `vfs.mem.VFM8.flushedContentsWithoutANameTakeNoNode`, which failed before (arena exhausted). VFM8's text says both.                                                                                                                  |
| 4   | ST8's weaker guarantee should not cover blobs                          | fixed        | ST8: the weaker guarantee covers only outputs another process wrote. A publisher writing its caller's bytes flushes through the writing description before closing it and records the caller's digest, never a rereading's. BGS13 says the same for `putBlob`, so a lost write is reported to `putBlob` or read back `corrupt`. The current code already does this.                                                     |
| 5   | Empty directories do not reach consumer keys                           | fixed        | BGS6 defines the **outputs digest**: one line per recorded entry, sorted by path, with its kind and path, and for a file its execute bit, size and digest. Consumer keys, adoption and nondeterminism checks, digest records, the whole-run record and the determinism check use it. §6's ST16 row: two productions differing by an empty directory differ downstream. A record-format change for layout 7.             |
| 6   | Driver diagnostics share the action's output namespace                 | fixed        | BGA7: diagnostics are the driver's and live outside `out/`, in a `diagnostics` file beside `record` with its size and digest recorded (empty is size 0). A missing or wrong one in a generation in place is corruption, an unreadable one `unreadable`, and a cached failure is replayed only with its diagnostics read whole. BGS6 checks a published failure's diagnostics. §3's layout row names the file. Layout 7. |
| 7   | A skipper that reads the token first can skip on a stale certificate   | fixed        | ST21: a skip lists `retiring/`, reads `pruned`, and reads the token last. A certificate names only an issued token and tokens are never reused, so a matching token read last was current from the certificate's write. §6's ST21 row adds the skipper. The analysis's T6 is restated and reproved.                                                                                                                     |
| 8   | ST8 forbids harmless waits; the test cannot see descriptor continuity  | fixed        | ST8: the precondition ends when the publisher opens the description it hashes and flushes through; a later wait through an independent description cannot take its error. §6's ST8 row records the description each read and the flush use, and adds an independent waiter after the publisher's open.                                                                                                                  |
| —   | (analysis) the in-memory hold set needs synchronization                | fixed        | ST13: every access to the in-memory set is under one lock (or sequentially consistent atomics), since an acquisition and a same-owner collection each write and then read; §6's ST13 row races two threads of one owner on one key.                                                                                                                                                                                     |

## Codex's disposition of review 12

It closes findings 1, 2 (for the reported lineage), 7 and, as weaker
guarantees, 4 and 8. Its partial closures are the findings above: 3 (2), 5
(1), 6 (5), 9 (3) and 10 (7).

## Tests

- `dub test :base`: 1112 passed, 4 skipped (two new tests).
- `dub test :store`: 26 passed.
- Both new tests were run on `d07fe73a1`, the code before the fix, with
  only the tests added in a scratch worktree, and failed: `safe/A` was
  missing from the image, and the node arena ran out.
- Not run: other packages, `ci commits build-each`, macOS, FreeBSD and
  Windows.

## What stays open

- D65 waits for the owner.
- §8 question 5 (closing ST8's residue for action outputs) waits for D3's
  measurement.
- Layout 7 carries the record-format changes: tree directory entries and
  the outputs digest (BGS6), a digest record's source generation (ST21), and
  diagnostics outside `out/` (BGA7). The build graph's current
  `out/output.log` is replaced there.
