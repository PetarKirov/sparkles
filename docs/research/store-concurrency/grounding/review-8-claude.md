# Review 8 of the store memory model (Claude, Opus 5.5, fresh context)

Reviewed commit `195a8b01c` (after review 7). Codex, the gate reviewer, stopped
at its usage limit before reporting, so an independent Claude reviewer with no
prior context reviewed the same commit, told to check the review-7 responses
and to look hardest at the text of the last two revisions. Its report is kept
as it was given.

---

# Review 8 of the store memory model (Claude)

I reviewed commit `195a8b01c`: `docs/specs/store/memory-model.md` (M), build graph §6 (B), `docs/specs/base/vfs/backends.md` VFM7–VFM8 and `libs/base/src/sparkles/base/vfs/mem.d`. Line numbers refer to those files at that commit.

**Summary.** I found no blocker. Under the stated assumptions, I could not build a schedule in which a live hold's generation moves or a corrupt or mixed generation is served. The §5 handshake still covers the new replacement order, and the pinned digest-record lookup (ST16) closes review 7's finding 4. I found five major problems:

- **Removal by selector (ST21).** It can still leave behind a digest record that matches its selector and was written after it listed `records/`. It can then report success, and a defective toolchain's digests are served afterwards. This is the case review 7's finding 6 fix does not cover.
- **Failed directory flush (ST31).** The new rule that an owner stops writing for the rest of its life contradicts every rule that requires cleanup after such a failure. Followed literally, the owner keeps its mark (so other owners get `busy` on that key) and keeps its claim on `eviction-due` (so eviction stops for the whole store).
- **Stale test row.** §6's ST18 row still describes the replacement order from before review 6, the order review 6 showed to be unsafe.
- **Replacement order (ST18).** The order is written as complete, yet it leaves out steps that ST21 and ST25 require of every move. It also turns a replacement of an absent key into a failure.
- **Fault injection.** The verification plan depends on injected failures that `MemVfs` cannot produce. §6's list of prerequisites leaves this out.

The rest are minor: the typed sampling verdicts, ordering and fibers in the fork detector, A5 not covering pinned files (and tmpfs `inode32` wraparound), what "abandon" means for a live owner's staged entry, flush errors seen across processes, and editorial drift between the two specifications.

## Findings

### 1. Major: a selector removal can miss a digest record written after its `records/` listing, and can report success after skipping a key

**Rule.** M:678–685 (ST21: "list `results/` before `records/`, and decide each key under its mark … so a key that leaves `results/` after the first listing is in `records/` by the second"); B:1188–1190 (BGS7); M:577–578 (ST17: skip on another owner's mark).

**Schedule A: the key leaves after the second listing.** R is `ci cache remove --toolchain X`. K is a compile result built by X.

1. R lists `results/`: K is there.
2. R lists `records/`: there is no `records/K`.
3. Evictor E marks K, scans (no mark from R yet), inspects K as `valid`, writes and flushes `records/K = D` from K's record (toolchain X), moves the generation, and removes its mark.
4. R reaches K (from its `results/` listing), marks it, and inspects: `absent`. Nothing is left to move. ST21's argument covers only a key that left between the two listings, so an implementation that removes records only for keys in its `records/` listing leaves D in place.
5. R flushes and reports success.
6. The next build looks K up: it is `absent`, and the pinned D is unchanged, so the compile is served X's digests (BGS5). Suppose the link's key is built from those digests and its result was published under the linker's identity, so the toolchain removal did not cover it. Then the link hits, and the binary that the removal was meant to retire is served.

**Schedule B: a skip on a mark.** At step 4, E's mark is still live when R scans. ST17 makes R skip K. Neither ST21 nor BGS7 treats a skip on a mark as a failure: BGS7 says to report entries held by a lease, and a mark is not a lease. E then writes D and moves the generation, and R reports success.

**Why this is not a blocker.** D is a genuine record of K. What fails is the stated guarantee that the removal "removes every digest record its selector matches" (ST21), not the store's own correctness.

**Fix.**

- For every key in either listing, decide the key under its own mark. Re-read both `results/<key>` and `records/<key>`, and remove a record that matches whichever listing the key came from. Under R's unskipped mark no evictor can write `records/<key>`: an evictor's scan would see R's mark, or R's scan would have seen the evictor's.
- Replace the rationale sentence with that argument.
- When a removal skips a matching key for any reason, a mark included, it must report the skip and not report success. Alternatively, it waits and retries, since marks are short-lived.
- Add schedule A to ST21's test row. The current row covers only a move between the two listings.

### 2. Major: "stop writing to the store for the rest of its life" contradicts the cleanup the other rules require

**Rule.** M:894–898 (ST31). It conflicts with:

- ST17: "then remove its mark";
- ST18's abort ends, M:597–608: "withdraws its hold, removes its mark";
- ST21, M:664–667: on a failed flush the eviction "skips the result" and then unmarks under ST17;
- ST10: "removes its claim when it ends";
- ST11 and ST23: withdrawal;
- ST34: close "remove[s] the owner file".

**Schedule.**

1. A long-lived owner E claims `eviction-due` (renamed to `eviction-due.E`).
2. E marks K, inspects K as `valid`, and writes `records/K`.
3. The flush of `records/` fails with `EIO`.
4. ST21 says to skip K and leave it in place. ST31 says E writes nothing more for the rest of its life. So E's `.moving-E-n` mark stays, and every other owner's lookup of K is `busy` (ST11 step 2) until E exits.
5. `eviction-due.E` also stays. ST10 renames a claim back only when its owner is dead, so no other evictor sees `eviction-due`, and the store grows past its bound for as long as E lives.

The same happens after a failed flush of `results/` and `trash/` once a move is done (ST24 and ST25), and after a failed settlement in a replacement (ST18, first end).

**Fix.** Define the stop narrowly. The owner makes no further change that needs to be durable: no publication, digest record, condemnation, move, retiring entry or token. It still:

- removes its own marks and lease files;
- withdraws its holds, or keeps them until release;
- creates `eviction-due` again before it drops its claim;
- closes as ST34 says, unlinking its owner file and closing its descriptor.

None of these steps needs a flush (ST31 already says journals, marks and lease files need none). Add a test: a directory flush fails mid-eviction, and another owner can then look K up and evict.

### 3. Major: §6's ST18 row asserts the replacement order that review 6 showed unsafe

**Rule.** M:1154: "a replacement from a freshly opened store runs through mark, move, its own acquisition, install, hand-off and unmark". ST18 (M:588–596) now requires mark, exclude, announce, scan, settle and move, check, install, hand-off, unmark. Announcing only after the move is exactly the order review 6's finding 1 broke: a collector that read the journal before the announcement and listed `leases/<key>/` after the mark was gone. The row dates from commit `7eaa396d9` and was not updated.

**Effect.** A test written to this row would enforce, or at least accept, the unsafe order.

**Fix.** Restate the row in ST18's order. Assert that the announcement completes before the scan opens `journals/`, and add a test for the third abort end (install done, hand-off failed), which no row exercises.

### 4. Major (contradiction, low impact): ST18's order omits steps ST21 and ST25 require, and an absent key cannot be replaced

**Rule.** M:588–608 says "A replacement is one operation, in this order". It conflicts with:

- ST21, M:686–691: "Whenever a move or a removal leaves a key with neither a result nor a digest record … must first create `retiring/<owner>-<n>` … then replace `prune-token`";
- ST25, M:769–774: a collector that moved a condemned generation "must remove its condemnation … before it removes its mark", after a flush of `results/` and `trash/` and an `absent` inspection under ST24;
- ST17, M:578: a failed rename skips the key.

**Schedules.**

- **Second abort end.** The replacement settles (removes `records/K`), moves the old generation, and its install rename fails. The key now has neither a result nor a digest record, permanently. No `retiring/` entry and no new token was written. A prune that certified token T earlier keeps skipping, and K's manifest is never dropped until something else changes the token. This costs a kept manifest and a miss, which is why the impact is low.
- **Condemned generation replaced.** The replacement moves the condemned generation and removes its mark, leaving `.condemned-<id>` in place, which ST25 forbids. The condemnation is harmless (it names an id no longer present), but the two rules disagree.
- **Absent key.** `ci cache replace` on a key whose result was evicted: the settlement removes the old digest record D, then the move fails with `ENOENT`. Under the first abort end ("a failed settlement or rename") the replacement withdraws, publishes nothing and reports failure. It has nonetheless deleted D and left the key empty, without a `retiring/` entry.

**Fix.**

- Fold the required steps into ST18's order: create a `retiring/` entry before the settlement whenever the key may end up with neither, and replace the token when the operation ends.
- After a move of a condemned generation: flush `results/` and `trash/`, inspect (`absent`), and remove the condemnation before unmarking.
- Treat `ENOENT` at the move as "nothing to move": go on to the check and the install.
- While editing, say in the scan step that it skips on another owner's hold as well as on another owner's mark. The text names only marks.

### 5. Major (verification plan): `MemVfs` cannot inject the failures that §6's tests depend on

**Rule.** M:1111 says the tests use "a fake file system (`MemVfs`) whose operations a test can pause and fail". M:1113–1117 lists "four things" the tests need (`flock`, type and mount-root checks, A3 listings, crash images) and leaves out fault injection.

**What the implementation can do.**

- VFM3's hook can only change the tree (`mem.d`, `Hook`).
- `sync` always succeeds and calls `flushed`, which marks every logged write to the node durable (mem.d:748–755, 1306–1318).
- The only error a test can force is "arena exhausted" (`ErrorKind.other`, VFM4).
- `EXDEV` is reachable through a mount.

**Rows this leaves unrunnable as written.**

- ST12: a short append, then space restored.
- ST14: journal creation failing at rotation.
- ST16: `EIO` on the record, giving `unreadable`.
- ST19: `EIO` under the mark.
- ST21: the record write fails, and the removal of the stale record fails.
- ST22: `removeTree` fails.
- ST23: `ENOSPC` at creation, and `EIO` at the directory flush.
- ST31: "a staged file whose flush fails once and then succeeds without writing the lost data", and a directory flush that fails.

The last ST31 case needs two things a stub cannot give: a `sync` that fails and marks nothing durable, and a later successful `sync` that still leaves the lost write out of the crash log permanently.

**Fix.**

- Add a VFM9 rule for fault injection: a failure scripted per call (error kind and errno), short writes, and a `sync` failure that drops the affected unflushed writes for good, so that later flushes cannot make them durable.
- List it in §6's prerequisites.
- Separately, the ST36 rows need a store-level seam for the fork epoch and process id. `MemVfs.fork` models descriptor and lock sharing only, not the atfork handler or a changed process id.

### 6. Minor: BGS12's typed verdict lacks `corrupt` for outputs that are missing, short or of the wrong kind, and one sentence is stale

**Rule.** B:1403–1407 gives three verdicts: `matches`, `mismatch` ("a digest proven different on bytes read in full") and `unreadable`. When the sampler finds an output missing (`ENOENT` under an in-place generation), or of the wrong size or kind, that is `corrupt` under ST16 item 5. None of the three verdicts fits it. If it falls into `unreadable`, "condemns nothing" leaves a provably corrupt generation uncondemned, which is review 7's finding 8 again for this class of corruption.

Separately, B:1420–1421 ("The lookup of a sampled result that did not match rehashes it, so BGS6 condemns it") predates the condemnation that now happens at once. After that condemnation, the fallback lookup's pre-check reports `condemned` and misses without announcing; it does not rehash.

**Fix.** Make the verdict ST16's outcome set: `hit`, `corrupt` (a digest mismatch, a missing output, or the wrong size or kind), `unreadable`, and `absent` (which cannot occur under the hold). Condemn on `corrupt`. Reword B:1420.

### 7. Minor: ST36's fork detector has a window, and a per-thread count is wrong under fibers

**Rule.** M:254–273.

**Ordering.** The rule fixes neither the order of the counter increment relative to the epoch/process-id check, nor where the decrement happens. Suppose a signal handler forks after an operation's check and before its increment. The child handler sees a count of 0, and the child returns into an operation that has already passed its check. It then acts as the parent's owner, and reads its own holds from a snapshot of the in-memory set taken at the fork (ST13 permits that for one's own owner). The precondition at M:265 makes this unsupported, so it is not a blocker, but the detector is meant to catch every fork that runs handlers. To do that, the increment has to come before the check and the decrement after the operation's last effect.

**Fibers.** The build graph runs lookups on fibers (`libs/build-graph/src/sparkles/build_graph/execute.d:5087–5092`), and close, release and replacement exclusion all wait. Suppose a fiber is parked inside a store operation and another fiber on the same thread forks through a call that runs handlers. `apps/ci` uses `std.process`, and the Phobos copy I could inspect (LDC 1.25's `std/process.d:987`) calls `fork()`. The count is nonzero, so the child `_exit`s before it reaches `exec`, and a `git` or compiler spawn fails for no visible reason. `posix_spawn`, which the executor uses (event-horizon `live.d`, `supervise.d`), runs no handlers and is unaffected.

**Fix.**

- Specify the order: increment before the check, decrement after the last effect.
- Keep the count per execution context (fiber), or forbid parking inside a store operation.
- State that on a thread with an operation in progress, any fork that runs handlers produces a child that exits at once, crash-report handlers that fork included.

### 8. Minor: A5 covers only directory handles, but ST16's record pin and ST3's check rely on files; tmpfs `inode32` breaks A5

**Rule.** M:1088–1089 (A5), M:556–565 (ST16: "a pinned file's identity cannot be reused"), M:214 (ST3).

A5 says nothing about non-directories, yet ST16's new argument depends on a pinned file keeping its identity.

On tmpfs, ST32 allows the file system, and `shmem_reserve_inode` (linux `mm/shmem.c:293–303`) wraps `next_ino` to 1 once it passes `UINT_MAX` without `full_inums`, which is the default unless `CONFIG_TMPFS_INODE64` is set (`fs/Kconfig:205–214`). The kernel's own help text warns this can leave "multiple files with the same inode number on a single device", live ones included. A long-lived `/tmp` reaches 2³² inode allocations on a busy CI host.

The consequences I found are benign:

- ST15 can misreport `corrupt`. The resulting condemnation names the moved generation's id, so it is stale and ignored.
- ST16 can match a record that was replaced while the lookup stayed paused across a wraparound.

So the issue is that A5 is stated as tested and true on every allowlisted file system, and that claim is overstated.

**Fix.** Extend A5 to pinned files. Either require `inode64` for tmpfs (it is visible in the mount options) or state the residue. Where cheap, ST16 can also compare the record's bytes or generation id.

### 9. Minor: ST31's "abandons that staging entry (garbage collection removes it)" conflicts with ST6 and ST9

**Rule.** M:893–895.

- ST6 lets garbage collection remove only a dead owner's staging entries, so a live long-lived owner's abandoned entries stay until it dies.
- ST9 requires a failed publication to return the outputs to the caller. "Abandon" does not say whether they are returned or discarded.
- Record temporary files ("written to a new name", M:923) have no location in §3 and no reclamation rule in ST6.

**Fix.**

- Say the owner removes its own abandoned entry, or returns it as ST9 requires and does not republish it.
- Fix where records are staged: in `staging/`, which ST6 already reclaims, or under an owner-tagged name that ST6 lists.

### 10. Minor: a retried condemnation by another owner can see a successful flush that proves nothing

**Rule.** M:735–738 (ST23: "a later detection retries. Creating an existing condemnation succeeds"), M:896–899.

**Schedule.**

1. Finder F1 creates `.condemned-g`, and its flush of `leases/K/` fails.
2. F1 sees the error and stops.
3. Finder F2 creates the same file ("exists" counts as success), opens a new descriptor and flushes `leases/K/`.
4. `errseq_sample` (linux `lib/errseq.c`) gives a descriptor opened after the error was seen no report of it. F2's flush returns 0 and F2 withdraws.

After a reboot, the condemnation may be gone. In practice a failed metadata commit on journaled `ext4`, `xfs` or `btrfs` aborts the journal or shuts the file system down, so F2's own operations fail. But the specification argues only per owner ("the owner must stop") and never states the property it relies on across owners.

**Fix.** State it as part of A7 or the fault model: a failed metadata flush leaves the file system refusing later metadata changes. Or have the retry remove the condemnation and create it again, so a new write carries it.

### 11. Minor: editorial drift between the two specifications

- B:1450 (BGS13): `putBlob(replacing)` "moves any existing **unleased** entry … first". ST18 ignores the replacer's own owner's leases and announces before its scan; the text should read "not leased by another live owner" and follow ST18's order.
- M:738: ST23 cites "lacks a generation id (ST16, item 5)", but item 5 does not mention the generation id.
- A4 (M:1093) says the store closes the owner descriptor "only in close", but ST3 (M:217–218) closes it on a failed registration. That is harmless, since the owner was never discoverable.
- §5's "What the claim needs from outside the store" (M:1063–1067) should add that nothing but the store closes or unlocks the owner descriptor, in any process sharing the descriptor table. ST36 forbids only _opening_ a store in a process that shares its table. A process that opens its store and then calls `clone(CLONE_FILES)` puts the owner descriptor in a shared table, where the child can close it.
- ST25 (M:773–774) lets the mover remove `.condemned-unidentified` only after moving an unidentified generation, while ST24 lets "whichever collector" remove it after an `absent` inspection. These two rules should agree.

## VFM7–VFM8 and `mem.d`

**Matches the specification:**

- **Processes and locks (VFM7):** `fork` copies a process's descriptors onto shared open files, `exit` releases them, and a lock is dropped only when the open file's last reference goes (`release`). `lockFile` conflicts across open files, not across processes, which is how `flock` behaves.
- **Listings (A3, VFO7):** a listing resumes by insertion order, so an entry present for the whole listing is reported even when the reported node is removed or reused.
- **Crash log (VFM8):**
  - each write is its own group, with its range and the file's resulting length;
  - a rename, including a rename that replaces its target, is one group, made durable by a flush of either directory (consistent with A7);
  - a directory flush covers that directory's links and unlinks, so a new directory's own entry needs its parent flushed;
  - `unflushedChanges` and `buildCrashImage` number changes the same way;
  - a fate can be given per change;
  - a node whose entry was not kept is unreachable.

**Gaps:**

- Fault injection (finding 5).
- `cut` models only a prefix of half the write. A tear that keeps a later page but not an earlier one is not modelled. ST35's digests catch it for records, journals need no flush, and the store never truncates, so I found no test this weakens.
- The model is more pessimistic than a journaled file system: it can keep a later metadata change while dropping an earlier one, which jbd2's ordered commits never do. That is safe, but a failure the oracle reports may be an image no real file system produces, and will need triage.
- Fork detection needs a store seam (finding 5).

## How the review 7 fixes hold up

| R7  | Assessment                                                                                                                                                                                                                             |
| --- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | Closed by precondition. The detector misses the window between check and increment, and a per-thread count is wrong under fibers (finding 7).                                                                                          |
| 2   | Closed (precondition stated in ST31 and A7).                                                                                                                                                                                           |
| 3   | Closed (narrower fault model).                                                                                                                                                                                                         |
| 4   | Closed. I traced an evictor dying before its move, a removal or replacement between pin and recheck, and the records bound unlinking the record: each misses. It relies on A5 for files (finding 8).                                   |
| 5   | Closed for both reported schedules.                                                                                                                                                                                                    |
| 6   | **Partly closed.** It covers a key moving between the two listings. A move after the second listing, and a skip on a mark, remain open (finding 1).                                                                                    |
| 7   | Closed. The `absent` inspection and the rule that an `other` reading removes no condemnation are sound; I traced a dead mover, the second cleaner and a reboot.                                                                        |
| 8   | Closed for definite mismatches. Missing or short outputs have no verdict (finding 6).                                                                                                                                                  |
| 9   | Closed for a process that opens in a shared table. A parent that shares its table after opening is not covered (finding 11).                                                                                                           |
| 10  | **Partly closed.** The three ends are defined, but they omit the `retiring/` entry and token, condemnation removal and the `ENOENT` case (finding 4). They also conflict with ST31 (finding 2), and the test row is stale (finding 3). |
| 11  | Closed for the owner itself. Gaps remain for abandoned entries of a live owner (finding 9) and for flush errors seen across processes (finding 10).                                                                                    |
| 12  | The residue is stated and accepted. Fresh random tokens are required.                                                                                                                                                                  |
| 13  | Closed: the oracle is restated, the participants added, and each write logged on its own range (verified in `mem.d`).                                                                                                                  |
| 14  | Closed (BGS4, ST26).                                                                                                                                                                                                                   |

## Checked and found correct

- **§5 with the new replacement order.** I traced a foreign collector whose scan starts before or after the replacement's announcement, a mark made before or after the replacement's leases listing, two replacements by different owners, and a same-owner collection (serialized by ST17). None moves the new generation under the replacement's hold. Ignoring every mark at the install is sound.
- **ST16 pinned digest record.** Absence is checked after the pin, so a "moved" outcome cannot be paired with a record. Every path that does not write a record removes the old one before it moves, so a condemned, removed or replaced generation never comes back as a digest hit. An eviction that reads `valid` writes recorded digests, which are correct even when the bytes later rot.
- **ST24/ST25 removal of condemnations.** A stale condemnation is removed only after `results/` and `trash/` are flushed, which makes a dead collector's undurable move durable. A crash image never has a condemned generation in place without its condemnation. Under the remover's own mark no publication can fill the key, a replacement included.
- **ST21 `retiring/` and token.** I checked prune certification and skipping against changes that start before the scan, during it, between its `retiring/` listing and its final token read, and after it; against crashes and owner death (garbage collection replaces the token before removing the entry); and against two concurrent prunes. No prune skips on a certificate that missed a change, apart from the stated residue of finding 12. The finding 5 durability fix (flush before success) holds.
- **ST11/ST12 withdrawal.** The new withdrawals (a replacement's first and second ends, a lookup served by a digest record) all happen before anything is handed out, as §5 requires.
- **BGS4, BGS5, BGS7 and BGS10 against ST11, ST16, ST18, ST19 and ST21.** These agree, apart from findings 1, 6 and 11.

## Could not verify

- Behaviour on real kernels: A1–A7 on each allowlisted file system, APFS `F_FULLFSYNC` on directories, btrfs's handling of a directory's own entry under `fsync`, and journal-abort behaviour under `errors=continue`.
- D runtime behaviour in a forked child (atfork ordering, thread-local storage, finalizers at `exit`).
- Whether the build graph parks fibers inside store operations in the layout-7 implementation, which does not exist yet (the Phobos `fork()` path matters only if it does).
- Any layout-7 store code: I reviewed the specifications and `mem.d` only, and ran nothing.
