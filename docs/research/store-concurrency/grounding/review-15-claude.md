# Review 15 of the store memory model (Claude)

Reviewed commit `3cbf33e02` (after review 14), the three-view correctness
argument included, by a fresh Claude Opus 5.5 reviewer at high effort, at
the owner's request, alongside codex. It was given the files and the scope,
not the authors' conclusions. Output kept verbatim.

---

I found no blocker. I found two major problems: one schedule that breaks S1 through the journal-parse cache, and one rule that can stop all eviction, the full-disk eviction included, while a single owner lives. The rest are minor: overstated claims, a mis-justified proof step, gaps in the proof's list of what it rests on, and fidelity problems in the crash-image replay. I read everything at `3cbf33e02` and edited nothing.

## Major

### M1. The journal-parse cache can keep a torn line and hide a hold (S1)

**Concerns:** ST13 (memory-model.md:551ff, "may cache a journal's parse… parse only the bytes after that point"), ST12:527 ("a later line of an unknown form [is] a hold on nothing"), A2, and T2 case 1 / §5 case 1.

A2 promises correct bytes only to a read that _starts after_ the write completed. The cache, however, keeps forever whatever a read that _overlapped_ an append returned, up to the last newline. Neither T2 nor §5 mentions the cache; case 1 assumes the hold is "seen" by a fresh read at M2.

On Linux 5.14, `filemap_read` reads `i_size` and then copies page data with no read barrier (mm/filemap.c:2562). The writer's data stores and its `i_size` store are plain stores. On a weakly ordered CPU (arm64) a reader can therefore see the new size, the newline, and stale zeros in the middle of the line. My recollection is that upstream later added a barrier for exactly this race; the local tree has none. Either way, the spec's own A2 does not rule this out.

The schedule:

1. Owner R appends `H abcdef\n` to `journals/R-1`.
2. At the same time, collector C (collection of some other key) reads `R-1` and gets `H \0\0\0ef\n`. That is a complete line of unknown form, so it holds nothing. C caches the parse through that offset.
3. R's acquisition of `abcdef` reaches H2 (no mark) and H3, and hands the path to a compiler.
4. Later, C marks `abcdef` (M1) and scans (M2, after H1: case 1). It reuses the cached prefix and parses only the new bytes, so it finds no hold.
5. C inspects, moves `results/abcdef` to `trash/` (M3) and deletes it. The compiler loses its input. S1 is violated.

**Fix:** never advance the cache past a line of unknown form; re-read it on the next pass. Within a layout (ST29) an unknown form is damage, so count it as "cannot read" (a hold on every key) rather than "nothing". Alternatively, give each line a short checksum and treat a failing line as incomplete.

### M2. A journal whose header write fails holds every key for its owner's whole life (liveness)

**Concerns:** ST12:526 (a malformed first line means "cannot read", a hold on every key; the §6 ST12 row confirms "incomplete first line: every key held"), ST13, and BGS5's full-disk eviction.

The schedule:

1. The disk is full.
2. Live owner R rotates its journal: the exclusive create of `journals/R-2` succeeds (inodes remain), but the header append fails with `ENOSPC` or writes part of the header.
3. ST12 forbids R to write `R-2` again. R starts `R-3`, whose header fails the same way, then falls back to lease files.
4. Every collector of every other owner now reads `R-2` and `R-3` as "hold on every key" and skips every key.
5. BGS5's full-disk eviction, which exists for exactly this moment, frees nothing until R closes.

The window between any journal's create and its header write blocks collections the same way, briefly.

**Fix:** an empty journal, or one with no complete first line, holds nothing. That is safe: no `H` line can complete before the header's newline, and a read that started after any `H` line completed sees the header (A2). Do not cache such a journal. Or have the owner unlink a journal it created whose header append failed, since it has announced nothing.

## Minor

1. **Holds are overstated** (contract items 2 and 6, memory-model.md:81 and 94; §1 "Hold"; S1 in the proof, line 56). A completed announcement does not stop a collector whose scan has already passed:

   1. C marks K (M1).
   2. C reads R's journal and lists `leases/K`, finding no hold.
   3. R appends `H K` (H1). R now "holds" K by §1's definition.
   4. C moves `results/K` (M3).
   5. R's H2 sees the mark and misses.

   "Eviction never moves a result while a live owner holds it" is false as written; only a hold whose check has passed protects anything. T2 is stated correctly; the contract, §1 and S1 should match it.

2. **§5 case 2 is mis-stated** (memory-model.md:1210). It says "then M1 precedes H1"; only M1 ≺ H2 follows, and M1 can overlap H1. The proof document fixed this (lines 430–436); the spec did not. Both texts also write "M3 follows H3" where M3 can overlap H3. The conclusion survives, since H2 ≺ M4 still holds by the chaining rule, but the text should say so.

3. **T5's argument for a holder is circular** (proof line 487). "g stays in place until R's hold ends (T2), so by I7 c exists throughout H2" uses T2, which applies only from H3 onward. A sound argument: if R opens g at H3, g was at `results/K` then. By I5 it was there throughout H2, so by I7 c was not removed before H3, and A3 reports it. The conclusion holds; the justification needs replacing.

4. **S3 is broader than contract item 4 and than T4.** S3 drops "without a hold", but T4 proves it for a holder's consumer only while the owner lives. The schedule:

   1. A compiler reads half of g1 through a held path.
   2. The `ci` process is killed. Its lock goes, because the compiler was exec'd and does not inherit the close-on-exec descriptor.
   3. C evicts g1.
   4. P publishes g2 at the same key.
   5. The compiler reads the rest from g2: a mix.

   ST14 admits that such consumers "lose every guarantee". Qualify S3 to match.

5. **An own-owner removal can race in-flight acquisitions** (ST18, BGS7). Removal "excludes" its owner's acquisitions on K by waiting for those in flight to end. One that ends during the wait has just handed a path to a new consumer, after the caller gave its "no consumer" guarantee. The schedule: thread T1 calls remove(K); thread T2's lookup of K is between H1 and H3; the removal waits; T2 hands the path to a compiler; the removal ignores its own holds and moves g. The guarantee cannot be kept by a caller with concurrent lookups. **Fix:** after taking the exclusion, skip if any acquisition of K completed with a hand-off since the removal began.

6. **The trusted base leaves out the in-operation fork.** ST36:301 says a fork that runs no handlers from inside a store operation is "not caught", with or without a marker page. A child of a raw `clone` from a signal handler during a marked collection can complete the rename its parent's scan authorised, possibly on a generation published since, which breaks S1. Proof §7 (line 649: "Where no marker page exists…") and the obligations in §5 list only the no-marker-page exclusions. Proof §7 also omits the `vfork`/`CLONE_VM` and `CLONE_FILES` obligations.

7. **One assumption is not stated.** A mark or lease file created through a held handle to a `leases/<key>/` that was removed concurrently would be invisible to every listing. Linux refuses such a create (`IS_DEADDIR`, fs/namei.c:2821/2843/3145). ST33's retry relies on that, but no assumption A1–A7 states it, and I could not check macOS. **Fix:** add it as an assumption, or require creation by path relative to `leases/`.

8. **"Durable" is undefined for a layout another process created** (ST31). The spec says creating a layout flushes its fixed directories, "so those are durable from then on". An opener that raced the creator cannot know the creator's flush finished, so it cannot tell where to stop flushing parents. **Fix:** have every writable opener flush `v<N>/` and the top directory once.

9. **Contract item 3 and ST4 disagree.** Item 3 makes the lock alone decide liveness. ST4 and I1 also require `owners/<owner>` to exist, so between ST34's file removal and its unlock the owner is dead under ST4 and alive under item 3.

10. **Smaller document mismatches.**
    - BGS7 states the own-lease exemption without ST18's "no acquisition in flight" condition.
    - BGS13's `replaceWaits` is set only for another owner's lease, not for another owner's mark, although ST18 also skips on a mark.
    - ST18's order for a replacement never lists the second, `absent`, inspection that ST24 requires before a condemnation is removed. §6's ST25 row implies it.

## Crash-image replay (mem.d against VFM8)

- **A kept rename can lose both names, which A7 forbids** (`replay`, link case, around mem.d:1347–1352). For a kept but non-durable rename, `neededMove` is false. If the destination is unreachable in the image (its creating change was dropped) and no later kept change links it, the link is skipped after the group's unlink already ran. The entry then has no name. For example: `mkdir U` (dropped), then `rename durable f → U/f` (kept). The result is neither `f` nor `U/f`, an image no ordered-journal file system produces. **Fix:** treat it like the durable case (force the change that named the directory) or refuse it.
- **It can crash instead of returning false.**
  - `landContent` allocates a new region of the file's full length for every write it lands (bump allocator, around mem.d:1846). Bytes therefore grow quadratically with the number of appends to a file: 10k journal lines of 40 bytes need about 2 GB.
  - Running out of arena hits `assert` (and `orphan`'s `assert(0)` for nodes) rather than failing, which contradicts VFM4's "arena exhausted" error.
  - `materialize` can also leave the directory's node orphaned when the entry's node is `none`.
  - **Fix:** reuse the node's capacity, and return refused when the arena is full.
- **Some images no real file system reaches** (over-approximations: possible false alarms, not missed bugs).
  - A symlink's target is logged as a separate change from its creation (`symlinkAt`:464, `symlink`:977), so an image can hold a symlink with an empty target.
  - A later write can land without an earlier one in the same sector.
  - A write after an unkept truncation lands on the old bytes ("xycdef"), which ext4 avoids by not reusing freed blocks before commit.
- **Checked and consistent with VFM8:**
  - groups and the unflushed-change count agree;
  - durable groups are kept whole;
  - the forced-predecessor rules (name conflicts, `rmdir` of a non-empty directory, a directory moved beneath itself) are implemented, and the restart loop terminates because each round forces one more group;
  - prefix images always build;
  - `loseWrites` keeps lost writes out of every image.

## Checked and found correct

- T2's two cases with the interval `≺` chaining, including the replacement case and the one-owner case under ST13's lock.
- T1's accuracy, including ST3's races with garbage collection over `.new-` files.
- The ST33 directory lifetime argument for marks and lease files.
- The borrow (T4) and ST15's order of steps 4 and 5.
- The digest record's double collect and the refusal check placed last.
- ST21's listing order for removals.
- The Dekker argument between two collectors or two replacements.
- The handling of `.condemned-unidentified`.
- T7's barriers (trash deletion, condemnation removal, record settlement).
- BGS12's protection against ABA through record bytes and generation ids.
- DB4 (no wait cycle).
- The proof's kernel citations (fs/namei.c:3295, fs/readdir.c:54–57) and ext4's `fsync` flush error path, which A7 already places out of scope.
- The MemVfs listing (A3 / VFO7).

## Not verified

- T6's 27,720 interleavings: I reasoned through the lemma but did not enumerate.
- A3 under churn on xfs, btrfs and APFS; APFS `F_FULLFSYNC` on directories.
- Whether macOS refuses creation in a removed directory.
- Whether the torn read in M1 occurs on current arm64 kernels; on x86 the write path appears to show readers only a prefix.
