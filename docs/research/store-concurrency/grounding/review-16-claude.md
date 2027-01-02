# Review 16 of the store memory model (Claude)

Reviewed commit `9b9150c91` (after reviews 15), the three-view correctness
argument included, by a fresh Claude Opus 5.5 reviewer at high effort,
alongside codex (whose run waited on its usage limit). It was given the
files and the scope, not the authors' conclusions. Output kept verbatim;
the probes it names were in the session's scratch directory.

---

I found no blocker. There is one major problem, and it is in the test infrastructure, not the protocol: `mem.d`'s crash-image replay refuses an image it must build, including the keep-nothing image, which VFM8 calls a model error. I confirmed it by running it. In the store protocol (ST1–ST36, §5, A1–A7) I found no schedule that breaks S1–S8. The other findings are minor: proof steps that need tightening, one possible deadlock, and statements in the build-graph spec or VFM8 that leave out or contradict what the store spec says.

All line numbers are at `9b9150c91`.

## Findings

### 1. Major: `buildCrashImage` refuses the keep-nothing image when an entry was renamed inside a directory before being removed

**Where:** `libs/base/src/sparkles/base/vfs/mem.d`, `replay`, the unlink case (around lines 1454–1475), checked against VFM8 (`docs/specs/base/vfs/backends.md` ~410–432).

**Sequence:**

1. `P/e/x` is durable; call `startCrashLog`.
2. `renameAt(e,"x",e,"y")` (change 0).
3. `unlinkAt(e,"y")` (change 1).
4. `rmdirAt(P,"e")`.
5. `sync(P)`. The `rmdir` is now durable; `e` was never flushed.
6. `buildCrashImage(keepNone)`.

**What happens:**

- Replay meets the durable `rmdir` and finds `x` still inside `e`.
- `unlinkBefore(i, e, x)` matches the directory and the node but not the name, so it returns change 1 (`unlink e/y`) and forces it.
- Replayed, change 1 finds nothing at `e/y` ("Only the entry it removed") and does nothing. The next pass sees change 1 already forced and returns `inconsistent`.
- Keeping change 1 alone is refused too. Its closure {0, 1} is a reachable image.

**Run results:** `keepNone` returned `false` with `inconsistent`; keep {0} built; keep {1} returned `inconsistent`.

**Store-shaped instance (also run):**

1. An eviction claims `eviction-due` by renaming it to `eviction-due.<owner>` inside `v7/`, then removes its claim (ST10).
2. The layout is set aside, the top directory flushed, and the aside emptied and removed (ST28).
3. A later opener flushes the top directory.

The keep-nothing image is refused here as well. So the planned ST28 crash test ("a power loss while a set-aside layout is being deleted") would assert-fail. For subsets of at most two changes that leave out change 0, the image is "inconsistent" and silently skipped, so reachable images go untested. Review 14 fixed `rmdir` refusal for moves out of the directory (the link half moves the node regardless of name), but not for pure unlinks.

**Fix:** when a forced unlink would not remove the node because the node sits under another name in the image, also force the last earlier change that linked the node at the unlink's name, recursively. Equivalently, add the dependency "removing `D/y` needs the change that linked `y`". Add `rename-in-dir → unlink → rmdir` with `keepNone` as a regression test.

### 2. Minor: tree edits that span directories make durable more than a real file system would

**Where:** `mem.d` `mkdirs`, `writeFile` via `splitParent` (lines 916, 941–943), `rename`/`remove` with `removeSubtree`. VFM8's claim at `backends.md` line 440, "Those only make a test fail that a real file system would pass, never the reverse", is false for these edits.

**Sequence (run):**

1. `startCrashLog`.
2. `writeFile("s/leases/k/o-1")`, acting out another owner. This creates `leases/k` and the file as one change.
3. The condemner creates `k/.condemned-g` and syncs it and `k`, but not `leases/`.
4. Keep nothing: the image keeps `leases/k/.condemned-g`.

The same setup with `mkdirAt` loses it, as it should. A test that sets up other participants with such tree edits would hide a missing ST23 `leases/` flush.

**Fix:** either give each directory entry a tree edit touches its own change, or document that multi-directory tree edits are atomic and must not stand in for a participant whose intermediate durability matters.

### 3. Minor: write fates cannot keep a write's tail without its head

**Where:** VFM8 and `landContent`. The fates are whole, the first half, or zeros. Real writeback of a multi-page write can land page 2 without page 1, with the file length covering both. The model cannot build that image, which again contradicts "never the reverse".

No store test is affected: ST35's `end <digest>` catches any tear, and journals do not matter after a reboot. VFM8 should name the limit or add a "tail only" fate.

### 4. Minor: a possible deadlock between ST14's exclusion and BGS3's adoption lookup

**Where:** ST14 (memory-model.md line 593), ST18's exclusion, BGS3 (SPEC.md line 1023), and the proof's DB4 at line 241 ("no cycle of waits can form").

**Sequence:**

1. Thread A's publication acquisition on K passes its check; its install fails with `EEXIST`.
2. Thread B starts a release (a run ending after its actions exited, a cancelled run) or an own-owner removal of K. It waits for A's acquisition, which is still in flight, and blocks new acquisitions.
3. A's adoption needs "a full lookup", which is a new acquisition. It cannot start until B ends, and B cannot end until A does.

Close does not hit this, because ST34 waits for publications first. Plain release and own-owner removal can. The build graph's BGS7 avoids the removal case; the release case depends on the implementation.

**Fix:** state that the adoption lookup reuses the publication's hold (its check already covers later opens) and only re-lists `leases/<key>/` for condemnations. Or make release wait for publications in flight, as close does. Narrow DB4 to match.

### 5. Minor: a step in T5's holder case does not follow from what it cites

**Where:** `correctness-three-views.md` line 505: "If R opens g at H3 … by I5 it had been there throughout H2."

I5 alone does not give this: `g` could have been installed after H2. The missing step is that a condemnation naming `g` exists only after `g` was published (ST23's finder read it in place), so `g` was in place from before H2 opened until H3.

That step does not work for `.condemned-unidentified`, which names "whatever generation at the key has no id" and can predate the generation it covers. I7 ("removed only after g left") is therefore not well-defined for it. This does no harm in practice, because an id-less generation is corrupt anyway, but the argument should say so.

### 6. Minor: S6 claims more than T6 proves

**Where:** the S6 row at proof line 61 says "whose scan missed it". T6 deliberately proves only "whose scan began after the change" and lists the two accepted exceptions. S6 should be worded the way T6 is.

### 7. Minor: BGS5 restates the prune skip without its order

**Where:** BGS5 (SPEC.md ~1161) says a prune "is skipped while `retiring/` lists nothing and `pruned` holds the current token". It leaves out the order that ST21 makes essential: list `retiring/`, then read `pruned`, then read the token last. Review 13, finding 7 broke exactly that order. BGS5 should cite the order or defer to ST21 without restating it.

### 8. Minor: proof housekeeping

- The preamble says the document is "as revised in answer to codex's review 14", but it contains review-15 changes.
- §1 says "each file-system call is one atomic step" and then, correctly, that calls overlap. The first sentence should go.
- The S1 row names only removal under ST18; T2 also names replacement.

## Checked and found correct

- **§5 and T2, both cases**, including:
  - the parse-cache argument;
  - torn reads: a torn line holds only its own bytes and zeros, so it never takes a valid form (ST1 bans NUL in keys);
  - the new "no complete first line holds nothing" rule: a torn header implies the read overlapped the header's append, so the H line completes after the read began and case 2 applies;
  - lease files under ST33's removal: a rmdir of an empty `leases/<K>/` during R's listing still leaves H1 ≺ M2;
  - one owner under the ST13 lock;
  - a replacement's own publication;
  - two replacements by different owners: at least one sees the other.
- **The ≺ chaining rule** in proof §1. The kernel citations hold at `7d2a07b76933`: `fs/namei.c:3295` (`inode_lock` for `O_CREAT`) and `fs/readdir.c:54–57`.
- **T1 accuracy.** I checked ST3's registration and its rename/check failure paths, GC removing `.new-` files, and same-name collisions; all err toward "alive" or need a 128-bit collision. A dead owner cannot finish a rename after its lock is released, even through io_uring: `RingVfs` (VFB5) submits `renameat` to io-wq workers, which `create_io_thread` makes with `CLONE_FILES` (`kernel/fork.c:2446`), so they keep the descriptor table, and with it the lock, while they run.
- **ST8's errseq account**: `errseq_sample` returns 0 for an unseen error. `sync` and `syncfs` do not consume a file's error.
- **ST21 and S5**: the eviction ordering (scan → inspect → flush `results/` → record → move); replacement and condemned moves removing the record first; the double-collect digest lookup; the refused-set check coming last.
- **T6's order lemma**, its three-agent cases, and the power-loss interaction with `retiring/` and the token (A6 orders the token flush before the entry removal).
- **I7 and ST24/ST25** across power loss, including stale-condemnation removal by a second collector.
- **T7**: complete-or-absent (a flush of a new entry includes `staging/`), and the barrier before deleting from `trash/`.
- **Consistency of the build-graph spec with the store spec**: BGS2/BGS3/BGS4/BGS6/BGS7/BGS10/BGS12/BGS13 agree with ST7–ST35, apart from finding 7.
- **`mem.d` replay terminates**: forced flags only grow, each restart forces a new group, and the subtree walk cannot hit `none`.
- **`mem.d` listing cursor** satisfies A3. The arena and fate arithmetic in `landContent` is in bounds.

## Not verified

- A3 on APFS and btrfs under churn; APFS `F_FULLFSYNC` on directories; A7's "file system refuses metadata changes after a failed flush" on each allowlisted file system.
- Whether io-wq work that is queued but not started can run after a SIGKILL group exit. I believe it cannot touch the store after the descriptor table goes, but I did not trace `io_wq` teardown fully. The spec should state that every store file operation runs in a context that shares the owner's descriptor table.
- ST36's marker page if code other than the store unmaps the inherited page in a child.
- The implementation in `libs/store`; I reviewed only the model.

The three probes that reproduce findings 1 and 2 are in the session's scratch directory, under `probe/` (`p1.d`, `p2.d`, `p3.d`). I built them with the dev shell's `ldc2` (`-i -I libs/base/src`); no repository file was changed.
