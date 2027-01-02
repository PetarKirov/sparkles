# Review 5 of the store memory model (Claude, Opus 5.5, fresh context)

Reviewed commit `7eaa396d9` (after review 4). Codex, the gate reviewer, stopped
at its usage limit before reporting, so an independent Claude reviewer with no
prior context reviewed the same commit, told to form its own view from the
documents and the code and to check the review-4 responses. Its report is kept
as it was given.

---

# Correctness review: `sparkles:store` memory model, commit `7eaa396d9`

## Verdict

I found **no blocker**: no schedule moves a held generation while the assumptions A1–A5 hold. I traced the handshake (§5) through every case the prompt named. That includes lease-file and journal holds, withdrawal, two threads in one owner, replacement, journal rotation, batch holds, the parse cache, and marks in a `leases/<key>/` directory that is removed and recreated. The core argument survives all of them.

I found **2 major** and **14 minor** problems:

- **Major 1:** condemnations are not durable under the specification's own crash model. Two separate schedules let a known-corrupt generation be served again after a power loss.
- **Major 2:** the verification plan in §6 cannot be carried out as written ("every interleaving", "any subset"), and its crash oracle does not cover condemnations.

The minor findings are wording contradictions between the store specification and the build-graph section, rules with gaps that would let an implementation hang or fail spuriously, a wrong cross-reference, and rationale that claims more than it shows.

Review 4's findings 1, 2, 4, 5, 7, 8, 11, 12 and 13 are closed by the text. Findings 3, 9 and 14 are closed for their reported schedules but leave residues, listed below. Findings 6 and 10 are only partly closed.

Line references are to files at `7eaa396d9`. **M** is `docs/specs/store/memory-model.md`; **B** is `docs/specs/build-primitives/build-graph/SPEC.md`.

---

## Major

### 1. A condemnation can be lost or undone by a power loss, so a known-corrupt generation is served again after reboot

ST31 promises that a condemnation is flushed "so a known corruption is not served again after a reboot" (M:701–702). Two schedules break that promise. A6 allows both, and §6's crash model would generate both.

**Schedule A: the `leases/<key>/` directory was created by someone else.**

1. Owner P's acquisition falls back to a lease file, or collector C makes a mark. Either one creates `leases/K/` and never flushes it, because "journals, marks and lease files need no flush" (M:713–714).
2. Diagnoser D holds K, finds generation G corrupt and creates `leases/K/.condemned-X`. It flushes that file and `leases/K/`, and does not flush `leases/` because it did not create `leases/K/` (M:581–582).
3. Power is lost. The entry `K` in `leases/` was never made durable. After reboot `leases/K/` does not exist, ST33 says a missing `leases/<key>/` holds no condemnation (M:365–366), and G is served.

The same gap applies one level up when `leases/` or `records/` was itself created without a flush. M:709–710 says only "of a new directory, its parent too", and "new" is undefined.

**Schedule B: the condemnation is removed before the move into `trash/` is durable.**

1. Collector C, holding its mark, moves the condemned G from `results/K` into `trash/`. ST31 requires `results/` and `trash/` to be flushed only "before anything in the moved tree is deleted" (M:703–706).
2. C removes `.condemned-X` (ST25, M:606–608: "before it removes its mark") and its mark. Neither removal is ordered after that flush.
3. Power is lost. The crash image keeps the unlink of `.condemned-X` and loses the rename. G is back at `results/K` with no condemnation and is served. ST21 removed the digest record, but that does not help: the result itself is present.

On ext4 and xfs, journal ordering makes both outcomes unlikely in practice. A6 and §6's crash model ("any subset of the unflushed ones that A6's barriers allow", M:897–899) explicitly allow them. The ST31 oracle (M:936: "complete or absent, no stale digest record, no record read as whole when cut") would not flag them. This is the same class as review 4's finding 6, so that finding is only partly closed.

**Fix:**

- In ST23, flush `leases/` always, not only "when it created `leases/<key>/`".
- State a general rule: a durable entry's flush walks up to the first ancestor known to be durable, and the store's fixed directories (`leases/`, `records/`, `results/`, `trash/`, `v7/`) are flushed when the layout is created.
- In ST25 and ST31, require a condemnation to be removed only after `results/` and `trash/` have been flushed following its generation's move.
- Add an oracle to ST31: "a generation that was condemned and flushed is never in place without its condemnation in any crash image".

### 2. §6 cannot be implemented as written, and its oracles miss condemnations

**The exploration.** M:957 says "each run explores every interleaving of four of these participants". With about 10 file operations per participant, which is low for a collector that marks, lists, reads journals, inspects in five steps, writes a record, flushes, writes the token, renames, flushes twice and unmarks, four participants have 40!/(10!)⁴ ≈ 4.7×10²¹ interleavings. Four participants of 6 operations each still have 24!/(6!)⁴ ≈ 2.3×10¹².

**The crash model.** M:897–899 says "any subset of the unflushed ones" at every cut. That is 2ᵏ images per cut. A publication with dozens of staged files has k in the dozens or more.

**The data granularity.** The model works at the level of whole operations. It cannot produce a torn or zero-extended unflushed write (xfs can show zeros in an extended region after a crash), which is exactly the case ST35 exists to catch.

**Oracle gaps.**

- No oracle for condemnation durability (finding 1).
- The exploration has no oracle that "no `absent` lookup is served by the digest record of a removed or condemned generation". ST21 has only a table row.
- No oracle for progress: a dead owner's marks and holds block nothing.

**Fix:**

- Specify the reduction: dynamic partial-order reduction with a stated independence relation (operations on different directory entries commute), or a preemption bound, and say which.
- Bound crash subsets: every subset up to size 2, plus subsets chosen at dependency boundaries.
- Model torn or zero-extended data for unflushed writes.
- Add the oracles above.
- Until then, say that the bounded exploration is a preemption-bounded or reduced search, not "every interleaving".

---

## Minor

### 3. ST23 cites the wrong item of ST16, and as written condemns unknown formats

M:587–588: "record is missing or malformed, or lacks a generation id (ST16, item 4), is condemned as `.condemned-unidentified`". Item 4 of ST16's ordered list is `other`, an unknown format, which "nothing else in such a record is judged" (M:472–473).

An implementation that follows the cross-reference would condemn another revision's entry, which BGS10 forbids (B:1254–1256).

**Fix:** cite item 5. Also state that a record format change within one layout must keep the version-line syntax; otherwise an older reader classifies the new record as malformed and condemns it.

### 4. ST11 does not order withdrawal after the condemnation it is required to flush

ST23 requires the hold to last "until the condemnation is flushed" (M:583–585). ST11's withdrawal conditions are "definitely missed, closed every handle, handed nothing" (M:352–355), and nothing ties them to ST23.

**Schedule:**

1. A lookup opens G and finds a digest mismatch.
2. It writes `D K`.
3. It then condemns.
4. A collector marks between steps 2 and 3, sees no hold and inspects G. G passes as `valid`, because inspection does not rehash.
5. The collector writes a digest record and moves G before the condemnation exists.

The harm is limited: the digest record carries the recorded, correct digests. But this is exactly the ordering ST23 exists to forbid.

**Fix:** add "and, when it found corruption with Publish, after its condemnation is flushed or has failed (ST23)" to ST11's withdrawal conditions.

### 5. An acquisition that is never resolved has no end, so close can wait forever

An acquisition ends "until the lookup misses or its result has been handed to the consumer" (M:133–135). ST14 and ST34 make release and close wait for every acquisition in flight (M:401–404, 253–255).

**Schedule:**

1. A run served by a whole-run record holds 100 keys in one batch (B:1367–1370). Each acquisition stays in flight until its action "is reached and served".
2. Action 50 fails and the run is cancelled.
3. Actions 51–100 are never reached: they neither miss nor hand off.
4. A literal implementation of ST34 blocks forever at close.

The same holds for a lookup interrupted by cancellation, and for BGS12's fallback (B:1384–1390), which never withdraws the batch's other holds.

**Fix:** define abandonment. An acquisition also ends when its owner abandons it, having handed nothing out and closed what it opened. It may then withdraw (ST11) or keep the hold until release.

### 6. BGS12 ignores the owner's own marks; ST11 counts them

B:1368–1369: "checks that no other process marks it". ST11 step 2 says "its own marks included" (M:334). §5's two-threads case depends on that (M:835–837).

If an eviction task inside the same owner runs during a run served by a whole-run record (BGS5 says eviction runs "in a task of its own", B:1044–1045), this schedule follows:

1. The eviction reads the in-memory set before the batch adds K.
2. The batch's check skips the same-owner mark.
3. The eviction moves G while the run serves it.

The code mirrors BGS12: `hold` is `lease && !markedByOthers`, and `marksByOthers` skips `who == holder` (libs/store/src/sparkles/store/store.d:1632, 1748). Today `ci` evicts after the run, through a separately opened store (apps/ci/src/graph_driver.d:2479; libs/build-graph/src/sparkles/build_graph/execute.d:6503), so this does not yet bite.

**Fix:** have BGS12 say "no live mark, its own owner's included (ST11)".

### 7. BGS4 says leases last until the run ends; ST11 withdraws them on a miss

B:996–997: "must lease every result it looks up … and must hold the lease until its run ends." ST11 withdraws a lookup's hold after a definite miss (M:350–359).

**Fix:** have BGS4 say "every result it is served or publishes", with a missed lookup withdrawing as ST11 says.

### 8. BGS5 relies on ST21 for prune tokens that ST21 does not require, and omits the condemnation trigger

- **Token on digest-record removal.** B:1088–1089 says each change that can make a manifest droppable, including a digest record that goes, "replaces `prune-token` before and after it (ST21)". ST21 covers only moves of generations (M:561–563). Removing a digest record under the records' bound is not a move, so the store specification never requires the token there.
- **Over-broad wording.** ST21's "can leave a manifest without a result" is broader than BGS's "without a digest record". As written, every valid eviction must replace the token, which defeats the skip.
- **Missing trigger.** BGS5's list of what creates `eviction-due` (B:1046–1049) omits condemnation, which ST10 requires (M:307–309).

**Fix:** move the token rule into a store rule that covers both events, in BGS's words, and add condemnation to BGS5's list.

### 9. A crash after the move, together with a concurrent prune, still certifies a droppable manifest

Schedule:

1. Collector writes T1.
2. A prune reads T1.
3. The collector moves G.
4. The prune scans, sees K absent and drops the manifest, or sees K present and keeps it if it scanned before step 3.
5. The prune writes `pruned=T1`.
6. The collector crashes before writing T2.

`pruned` now equals the token permanently. The rationale "the token before the move survives a crash" (M:569–571) does not cover this.

The cost is efficiency only, because a lookup misses on such a manifest anyway.

**Fix:** state that this residue exists, or have the next collector or garbage collection that finds a dead owner's work replace the token.

### 10. A replacement can destroy the old result and then fail because of a transient mark it could safely ignore

ST18's replacement installs through an acquisition whose check ignores only its own mark (M:514–516).

**Schedule:**

1. Replacement R marks K, scans, and moves G.
2. Evictor E of another owner marks K, then sees R's mark and skips.
3. R's install check sees E's live mark and misses.

K is left absent with no digest record, and `ci cache replace` fails although nothing held the result.

Every other mark that is live at R's install either was seen in R's scan, in which case R had already skipped, or belongs to a collector whose own scan sees R's mark and skips. So ignoring every mark at R's install is safe.

**Fix:** let the replacement's install check ignore all marks, and say why. Otherwise, document the spurious failure.

### 11. Two collectors that mark one key both skip, and eviction is not re-armed

ST17: "a live mark of another owner, found in the same scan, must make it skip" (M:502–503). Both collectors can see each other's mark. ST10 re-creates `eviction-due` only for "a held result over a bound, a held condemned generation" (M:313–315). A key skipped because of a mark is not on that list, so the bound waits for the next growth.

**Fix:** treat a skip caused by a mark as unfinished work under ST10.

### 12. ST24's "must not serve" is absolute; the protocol only provides it relative to the check's listing

M:597–601 forbids serving any generation a condemnation names. ST11 step 3 and §5 ("A condemnation after H2", M:844–845) allow serving one condemned after the listing. ST24's test row is already stated relative to the listing.

**Fix:** state ST24 relative to the listing of `leases/<key>/` that the lookup or borrow made.

### 13. `pthread_atfork` does not cover every fork, and process ids are discarded when they would help

ST36 (M:235–243) says the store must fail in "a child forked without `exec`". These paths run no handlers:

- glibc's `_Fork` (2.34 and later);
- the `clone()` wrapper and raw `clone`;
- `vfork` used beyond an immediate `exec`.

`clone(CLONE_NEWPID)`, the namespace case the rule cites, is one of them. Comparing process ids is unreliable in only one direction (an equal pid in a new namespace), so a different pid always means a fork.

**Fix:**

- Invalidate when either the fork epoch set by the handler has changed or `getpid()` differs from the saved pid.
- Name forks that run no handlers as a caller precondition.
- Require the invalidation check before any internal lock is taken, since a mutex inherited across a fork may be held.

### 14. ST8's rationale for writable directories claims too much

M:296–297: "directories stay writable, because moving a directory to `trash/` needs it." On Linux only the moved directory itself needs `MAY_WRITE`, to rewrite its `..` (local kernel `7d2a07b76933`, fs/namei.c:4502–4505). The `out/` directory and its subdirectories could be mode `0555`, with deletion from `trash/` restoring the mode first. As specified, a consumer reaching `out/` through the run's link can add files to a published generation, and nothing detects it, since checks cover only declared outputs.

**Fix:** make every directory except `results/<key>` itself read-only, and add mode restoration to deletion from `trash/`.

### 15. A record in an unknown format is never evicted

ST19 leaves an `other` entry in place (M:537). After a record-format bump within one layout, older-format entries count against the bound and are never evicted by the newer revision. If the older revision never runs again, those bytes stay until the layout changes.

**Fix:**

- Let eviction under the size bound move an `other` generation with no digest record, since moving destroys no information another build relies on.
- Or require every record-format change to take a new layout.

### 16. Smaller gaps

- **Unguarded digest-record rewrite.** BGS5's rewrite on nondeterminism ("the new digests replace it", B:1074–1077) is not ordered under a hold or mark. ST21 implies that every write of a digest record happens under the mark. I found no harmful schedule, because those digests come from a fresh execution. Still, state that this write happens under a hold that passed its check, so it cannot interleave with a collector settling the same key.
- **Journal header.** ST12 does not say what a journal with a malformed first line means. A reader that treats it as "no holds" is unsafe. It should count as "cannot read", which is a hold.
- **"Wait" versus "skip".** BGS7 says removal and replacement "must wait" (B:1173). ST17 and ST18 skip and report. Use one word.
- **Rights table.** Collect writes `records/`, `prune-token`, `eviction-due` and removes condemnations (ST21, ST25), but §2's Collect row (M:149) lists none of them.
- **Failed registration.** ST3 does not say to close a `.new-` descriptor whose rename failed for a reason other than `ENOENT`.

---

## Review-4 responses: what actually closed

| #   | Closed?                      | Note                                                                                                                                                         |
| --- | ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 1   | Yes                          | One exclusive lease file per acquisition. I re-ran the review's schedule against §5's lease-file case: the remaining file keeps the directory and is listed. |
| 2   | Yes                          | Residue: the spurious failure in finding 10.                                                                                                                 |
| 3   | Yes, for the schedule        | Residue: withdrawal is not ordered after condemnation (finding 4).                                                                                           |
| 4   | Yes                          | `wrong kind`, `other` and `inconclusive` each have an action.                                                                                                |
| 5   | Yes                          | ST21 covers every move; the diagnoser holds the key.                                                                                                         |
| 6   | **Partly**                   | Finding 1, schedules A and B.                                                                                                                                |
| 7   | Yes                          | ST28 and ST31 flush the top directory before deletion.                                                                                                       |
| 8   | Yes, within the precondition | Journals and per-key directories stay an environmental precondition.                                                                                         |
| 9   | Yes, for the schedule        | Residue: crash plus concurrent prune (finding 9), efficiency only.                                                                                           |
| 10  | **Partly**                   | Finding 2.                                                                                                                                                   |
| 11  | Yes                          |                                                                                                                                                              |
| 12  | Yes                          | macOS symbolic links need `O_SYMLINK` to pin; unstated.                                                                                                      |
| 13  | Yes, in the text             | Residue: fork paths that run no handler (finding 13).                                                                                                        |
| 14  | Mostly                       | New disagreements with BGS: findings 6, 7, 8.                                                                                                                |

---

## Checked and found correct

- **§5, both cases.** M1 < M2 < H1-end < H2 forces R to see the mark. M2 after H1 forces C to see the journal line (A2) or the lease file. A non-empty `leases/K/` cannot be removed, so mark and lease file share one directory instance.
- **ST33 interleavings.** Directory removal and recreation cannot hide a mark completed before H2.
- **One owner, two threads.** The in-memory set is incremented before the check; the own-owner collector reads it after M1. Withdrawal decrements leave other holds counted.
- **Journal edge cases.** A sealed journal whose withdrawal cannot be written errs towards holding. A partial batch append (complete lines count, the incomplete line is ignored) is safe. The parse cache is keyed by bytes read through one descriptor, and keeps counts that can go down.
- **ST14 against ST18.** Exclusion closes release before hand-off and same-owner replacement before hand-off.
- **Two collectors of one key.** At most one passes its scan while their marks overlap, so ST19's inspection is stable until the rename. Publishers that passed their check before the mark are seen as holds.
- **ST15 order.** Condemnation listing, then the final identity check, plus A5, plus ST25's "remove only after move" gives a sound decision point. Byte-identical records across two borrows include the generation id.
- **Liveness.** The ST3 and ST4 registration and probe races, including garbage collection taking a `.new-` lock, are sound. Remembering "dead" is safe; remembering "alive" is conservative.
- **ST21 ordering for digest records:** written and flushed before a valid move; removed and flushed before every other move.
- **ST28.** The exclusive layout lock, the re-check under it, and the flush of the top directory before deletion.
- **`STATX_ATTR_MOUNT_ROOT`** is computed for the examined path, so a descriptor-based check works on a bind-mounted file (local kernel, fs/stat.c:211–212).
- **Consumers.** `repo-stats` keys are 64-hex BLAKE3 digests, which satisfy ST1, and it keeps bytes, not paths (apps/repo-stats/src/repo_stats/store_cache.d:28–31). `ci` evicts after the run through a separate store (apps/ci/src/graph_driver.d:2479), so ST18's own-hold rule is not stressed today. Actions run with the worktree as their working directory, not a store path (libs/build-graph/src/sparkles/build_graph/execute.d:215).

## Not verified

- A3 under heavy churn, and A6, on real ext4, xfs, btrfs, tmpfs and APFS, including APFS directory `F_FULLFSYNC`.
- Whether btrfs makes a directory's own entry durable when that directory is flushed. This decides how likely schedule A is on btrfs.
- Whether `runGraph` waits for every running action on cancellation, or after an exception passes through `finish()`'s `scope(exit)`, before the store closes (libs/build-graph/src/sparkles/build_graph/execute.d:5102–5131). ST14 requires it, and I could not establish it from the executor code in the time available.
- How the D runtime behaves in a forked child: destructors, the GC and module destructors.
- D3's cost threshold.
- None of the target layout 7 is implemented (the code is layout 6, libs/store/src/sparkles/store/store.d:100), so every judgement here is about the specification.
