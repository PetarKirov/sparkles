# Review 17 of the store memory model (Claude)

Reviewed commit `2652eb1e5`: the specification, the three-view correctness
argument, and layout-7 milestones 1–3 of the implementation. The reviewer
was a fresh Claude Opus agent, given the files and the scope but not the
authors' conclusions. Codex's run of round 17 waited on its usage limit.
The output is kept verbatim. The probes it names were in
`/home/zlx/code/tmp/store-review17-probes/`, outside the repository.

---

**Verdict.** The specification's core handshake (§5) and the proof's T1/T2 hold as written, with one overstated step in ST18's "word" argument. The new modules hold up well when read on their own. `owners.d`, `fork_guard.d`, `layout.d`, `journal.d`, and the announce/seal/withdraw logic and ST33 creation in `holds.d` match their rules. The defects are in how `store.d` puts them together now that one owner admits concurrent threads, and in layout-6 code it still runs:

- a lookup that finds corruption moves a generation another owner holds;
- a publication's cleanup deletes another collection's mark;
- a replacement deadlocks against a release or an eviction;
- garbage collection lists `trash/` a second time after its flush;
- close does not wait for collections.

I reproduced four of these with probes. `dub test :store` passes (71 tests), and none of those tests catches any of the findings below.

Probes: `/home/zlx/code/tmp/store-review17-probes/probes.d`, built with `dub build --single` and run as `./store_review17_probes <name>`.

## Findings

### 1. Major: a lookup or verification that finds corruption moves a held generation without scanning (confirmed by running)

**Where.** `discard`, `libs/store/src/sparkles/store/store.d:2886-2941`, called from `lookUp` (:1132) and `verify` (:2213, :2239). It marks, takes the BGS6 `.repair` lock, checks identity and renames into `trash/`. It never runs ST13's scan.

**Schedule (probe `discard`).**

1. Owner A runs `putBlob("k")`, then releases.
2. Owner R runs `find("k")`, which hits; R holds k and has its path.
3. `results/k/out/blob` grows by one byte.
4. A runs `find("k")`. The size check calls `corrupt` → `discard` → rename into `trash/`.
5. `r.published("k") == false`. R's held generation is gone, and the next garbage collection deletes it.

**Rules broken.** ST17 ("nothing else moves a generation"), ST23 ("must not move the generation"), contract item 5, and §5's claim.

This is the layout-6 behaviour that milestone 5 replaces. But the code already writes `v7/` and layout-7 owners, so any build of this branch can break a consumer's input.

**Fix.** Until condemnation lands, make `discard` a proper ST17 collection: mark, run `leasedByOthers`, skip when held. Or report the corruption and move nothing.

### 2. Major: a publication's `scope(exit) unmark(key)` deletes another collection's mark, so a later acquisition by another owner gets a generation that then moves (confirmed by running)

**Where.**

- `publish`, `store.d:1386-1387`, and `putBlob`, `:1491-1492`, unconditionally call `unmark(key)`.
- `unmark` (:2598-2614) removes whatever `markOf[key]` names, including a mark another thread's collection made.
- `markedByOthers(key, markOf.get(key, null))` (:1395, :1497) also waives that other operation's mark, against ST11 step 2 ("except the mark made by the very operation that is holding").

**Schedule (probe `marksteal`; real threads give the same effects, with P in flight before C's exclusion).**

1. Owner A, thread C: `remove(k, word = handOffCount(k))` creates `.moving-A-1` and waits in `beginRelease` for A's acquisitions.
2. Owner A, thread P (already in flight): `putBlob(k)` without replacing. Its install fails because k exists. Its adoption `find` misses on C's mark, so `putBlob` returns false and its `scope(exit)` unmark deletes `.moving-A-1`.
3. C proceeds. The count still equals the word because P handed nothing out. The scan finds no hold from another owner (R has none yet).
4. In the probe's `beforeTrash` hook, owner R runs `find(k)`. R's H1 comes after C read R's journal, and R's H2 lists no mark, so R hits.
5. C moves k. Output: `mark gone: true; R's lookup hit: true; removed: ["k"]; results/k still there: false`.

**Rules broken.** ST17 ("only the collection that created a mark removes it"), I4, and §5's second case.

**Fix.** Have `publish` and `putBlob` remove only a mark they made themselves. Record the mark name returned by their own `trashUnleased`, and never read `markOf[key]` as theirs. Keep `markOf` per operation or under a lock (finding 6).

### 3. Major: a replacement deadlocks with a release, an eviction, a removal or another replacement in the same owner (confirmed by running)

**Where.**

- `publish` enters the gate as an acquisition (`store.d:1353`) and leases (:1381) before `trashUnleased` calls `gate.beginRelease()` (:2546).
- `beginRelease` (`holds.d:375-385`) first waits `while (releasing)`, then waits for `inFlight > mine`.

A releaser R sets `releasing` and waits for the replacement's acquisition. The replacement, inside its acquisition, waits for R's `releasing` to clear. Two replacements on two threads deadlock the same way.

**Schedule (probe `deadlock`).**

1. Publish k, then release.
2. Call `publish(…, replacing: true, word)`. Its `beforePublication` hook starts a thread that calls `releaseLeases()`.
3. After 5 s, neither the release nor the replacement has returned.

**Rule broken.** ST14: "the waits inside one owner never form a cycle". The specification's order for a replacement (ST18: mark; exclude; then announce) avoids this. The code announces first and enters the gate before excluding.

**Fix.** Begin the exclusion before the replacement's acquisition, as ST18 orders it, and do not treat the publication as an in-flight acquisition of the gate. Alternatively, have a releaser that is inside an acquisition give up (report "waits") instead of waiting on another releaser. Add the two-thread test.

Exclusion also ends at `trashUnleased`'s return (:2552), before install and mark removal. That is harmless, because own marks still make lookups miss, but it differs from ST18's stated span.

### 4. Major: garbage collection lists `trash/` again after its flush and deletes a tree moved since (confirmed by running, on MemVfs crash images)

**Where.** `collectGarbage`, `store.d:2083-2090`, calls `names("trash")` before `flushForTrashDeletion()` and then iterates a second `names("trash")` taken after the flush.

**Schedule (probe `st20`).**

1. Start the crash log, remove k1, run garbage collection.
2. In `beforeEmptyingTrash`, which runs after the flush, another collector moves k2 into `trash/`.
3. Garbage collection deletes k2's tree.
4. A crash image that keeps only the unlink of `out/blob` (change 18) is built. It has `results/k2` in place without `out/blob`: a corrupt published generation after reboot.

**Rules broken.** ST20 and ST31. The existing test `store.ST20.trashDeletedAfterFlush` passes because nothing moves after the flush.

**Fix.** Delete only the names listed before the flush. Extend the test with a move inside the hook.

### 5. Major: `close` does not wait for collections in flight (found by reading only)

**Where.** `close` → `endJournal`, `store.d:2684-2722`. `beginRelease` waits only for acquisitions and for a release window that is open at that moment.

**Schedule.**

1. Thread E runs `evict` or `remove` across many keys and sits between key 1's `endRelease` and key 2's `mark`.
2. Thread X calls `close()`. `endJournal` passes, the owner file is removed and unlocked.
3. E creates `.moving-A-n` for a dead owner, scans (reading R's journal before R's H1), and renames.
4. R's H2 judges the mark dead (ST4) and uses the generation.

**Rules broken.** ST34, which requires waiting for "every … collection of that owner in flight", and T1's accuracy.

There is also no closed state: after `close()`, `find`, `publish` and the rest still run, announcing in new journals of a dead owner.

**Fix.** Count every Store operation in an owner-wide in-flight counter (the `enterOperation` points are the place). Have `close` mark the store closed, drain that counter, and refuse operations afterwards.

### 6. Minor: per-store state written by concurrent threads without a lock (found by reading only)

**Where.**

- `markOf` and `nextMark` (:2577, :2585). The ST17 one-collection-per-key check races.
- `staged++` (:1366, :1467, :2665, :2923, :2982).
- `lastTrashed` (:2665). `evict(reclaim)` at :2352-2356 can delete another thread's trash entry, possibly one renamed after its own flush, which is finding 4 again.
- `note`, `replaceWaits`, `trashedOld`, `discarded`, `unsettled`, `brokenSeen`.
- `journalCache.forget` in `collectGarbage` (:2122) runs outside the releasers' serialization.

Concurrent writes to a D associative array are undefined behaviour.

**Fix.** Put this state behind one mutex, or make it per operation.

### 7. Minor: `hold()` is two acquisitions, and the gate exempts a release made from inside the releaser's own acquisition (found by reading only)

**Where.**

- `hold` (`store.d:1910`) is `lease(k) && !markedByOthers(k)`, with no gate or fork check around the pair. A release on another thread between them moves the announcement before the check and before use (ST14's rationale case).
- `beginRelease`'s `mine` exemption (`holds.d:377`) lets `releaseLeases()` called from a callback the store makes during the caller's own `find` (`evidence`) proceed. That moves the in-flight acquisition's own announcement before its hand-off.

**Fix.** Wrap `hold` in one `gate.enter()` with a fork check. Allow the exemption only for the replacement path, and refuse or defer a release from inside an acquisition.

### 8. Minor: hand-offs made through `lease`, `leaseAll`, `holdAll` and `hold` are not counted for ST18 (found by reading only)

**Where.** `handedOut` is called only on a `find` hit and in `publish` (:1062, :1435).

BGS12's whole-run path serves results through `holdAll` and links them. A removal given a word earlier would not see those hand-offs. The build graph turns the whole-run path off when replacing (`execute.d:1311`), so this is a gap in the API, not a reachable bug in `ci`.

**Fix.** Count a hand-off in every hold-taking entry point that returns success. Over-counting is always safe.

### 9. Minor: destroying a Store in a forked child closes descriptors (found by reading only)

**Where.** `Owner` and `LayoutLock` abandon their descriptors (`owners.d:221-225`, `layout.d:45-49`). `Store` has no destructor guard, so the destructors of `v`, `ownersDir` and `holds.journal` close their descriptors in the child.

ST36 says destroying the inherited value "must not operate on any descriptor". In a `CLONE_FILES` child without `CLONE_VM` (marker page wiped, table shared), this closes the parent's journal and directory descriptors. A reused descriptor number could then redirect the parent's relative operations.

**Fix.** Add a `Store.~this` that abandons every member handle when `!guard.stillOwner`. That needs an `abandon` on `Dir`.

### 10. Minor, specification and proof: the ST18 word argument is overstated

**Where.** T2's last paragraph and T4 claim "a consumer started after the word was handed its path by an acquisition that raised the count after that read". A caller can start a new consumer after the word on a path handed out before it, such as the run's output link, with no new acquisition.

ST18 says the word covers consumers started before it is given. It does not forbid starting one afterwards from an old path while the removal is pending. Neither the counter nor the proof covers that.

**Fix.** State it in ST18 and the proof: the word also promises that the caller starts no consumer of a path it already holds until the removal or replacement ends. The build graph's replacement meets this, because the old generation is never linked in a replacement run.

## Checked and found correct

- **ST2–ST5.** Name drawing, exclusive create, lock before rename, no-replace rename, the post-rename identity check (including the replaced `.new-` race test), no artefacts before registration, every probe outcome, `.new-` never judged dead, and `removeAbandonedNew` checking identity after taking the lock.
- **ST34 order inside `Owner.close`.** Unlink, then `LOCK_UN`, then close. `LayoutLock.close` likewise.
- **ST36 guard.** The marker page with `MADV_WIPEONFORK` and a remap at a fresh address, the epoch through `pthread_atfork`, `_exit` when the forking thread's thread-local operation count is nonzero, and the fork check before any store lock (`forkCheck` mixin first).
- **ST28.** Shared lock before opening `v7/`. Exclusive non-blocking lock for `setAside`, a decision under the lock, a per-owner counter in the aside name, release, then flush. `deleteAside` opens, checks identity, flushes the top directory, then deletes through the handle. ST29: unlocked layouts are collected only with `unlockedToo`, and older asides are not deleted automatically.
- **ST12/ST13 parsing.** The header must match its own name. Torn lines containing zeros are unreadable. An incomplete last line is ignored. The cache never advances past an unknown line, never caches an unheaded journal, and treats a short read as a hold on every key. Batch-tear cases hold under A2.
- **Holds.** One append per batch. Sealing after a failed or partial append. A failed header removes the journal. Lease-file fallback. Withdrawal only on the current journal. Because `holdKeyLocked` deduplicates, each key has at most one place, so withdrawing "the last place" is the acquisition's own. The `relying` count keeps a shared announcement until no acquisition relies on it. Lock order (`leasedLock` → `writing` → `lock`) is consistent.
- **ST33 `createInLeases`.** Create through the handle, then check identity, retrying on `ENOENT` or a mismatch. Marks and lease files both use it.
- **ST11 checks count the owner's own marks.** `markedByOthers` includes the holder's own (despite its name). Eviction treats own holds as holds. A removal reads the hand-off count after its exclusion (`trashUnleased`). Scans list `leases/<k>` and `journals/` after the mark.
- **§5 proof cases** for ordinary acquisitions, batches, a replacement's publication, and withdrawal, under the rules as stated.
- **VFM8 fixes in `mem.d`.** A symlink target lands whole on first materialization (`land` forces whole for symlinks at :1676). An unlink whose directory is missing forces the change that named the entry. Both new tests exercise the reported schedules.

## Not verified

- A2 and A3 on real kernels, and the macOS and FreeBSD paths of `fork_guard`.
- MemVfs replay beyond the two new fixes: for example, an unlink whose required link was already forced, which falls through to `break`.
- `handles.d` `lock`, `unlock`, `abandon` and `Dir.sync`, beyond reading: they look correct, and `abandon` only clears `open`.
- T5–T8 and I7–I10 in detail. They concern rules not yet implemented.
- Thread safety of MemVfs: the probes are single-threaded except `deadlock`, which uses the real backend.
- Whether any `ci` path calls the Store from more than one thread. The build graph appears to call it from one thread with fibers and blocking I/O, so findings 3, 5, 6 and 7 are library-level hazards that `ci` does not reach today.
