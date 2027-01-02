# Review 2 of the store memory model (Claude, Opus 5.5, fresh context)

Reviewed commit `8199695b8` (version 2 of the specification). Codex, the
intended reviewer, stopped at its usage limit before reporting, so an
independent Claude reviewer with no prior context ran the same prompt
(`review-2-prompt.md`), told only to form its own view from the documents and
the code. Output kept as it reported it, with its verbatim structure.

---

# Review of the `sparkles:store` memory model v2 (commit 8199695b8)

I found 2 blockers, 7 major and 9 minor problems. The core handshake argument holds for two distinct live owners, but the spec loses one rule the code already has, rests on a listing assumption the repository's own VFS model contradicts, and adds a condemnation identity that is not stable over time. I edited no files and did not use the web.

## Findings

### 1. Blocker: a failed journal append can make a later, successful hold invisible (ST11, ST12, ST14)

**Scenario (full disk, which BGS5 plans for):**

1. Owner R appends `H k1\n`. The write stops after `H k1` with `ENOSPC`.
2. Following ST11, R falls back to `leases/k1/R`.
3. Space comes back. R holds `k2` by appending `H k2\n` to the same journal. The write completes.
4. The journal now contains the line `H k1H k2`. Under ST12 that is "a line of an unknown form", so it is "a hold on nothing".
5. R's check (step 2) finds no mark, so R uses `k2`.
6. A collector reads the complete journal, finds no hold on `k2`, and moves it. The `U` lines have the same problem.

**Evidence:**

- memory-model.md:268–270 says "writes that complete the line" but never says the journal must stop being used after a failed write.
- memory-model.md:285–288 makes an unknown line a hold on nothing.
- memory-model.md:300–302 covers lease files only for "a hold taken without a journal".
- The code already knows this: `store.d:1606–1611` has the comment "A partial line would run into the next: no more leases" and sets `journaling = false`. The spec dropped that rule. The §5 case "A failed append" (line 509) assumes it without stating it.

**Fix:**

- Normative rule: after any failed or short append, the owner never writes that journal again. It either rotates to a new journal (ST14) or uses lease files only. An alternative is to write a lone `\n` first, but that can also fail.
- Add a test: a short write, then a later successful append; the collector must still see the hold.

### 2. Blocker for the proof as stated: A3 contradicts the repository's own VFS spec and fake file system, and ST32 does not check it

**The problem:**

- A3 says a listing reports every entry that existed for the whole listing (memory-model.md:527–528).
- The repository says otherwise:
  - VFD3 (`docs/specs/base/vfs/SPEC.md:714–720`): "removing entries during a listing can make the listing skip some."
  - MemVfs models exactly that (`libs/base/src/sparkles/base/vfs/mem.d:460–466`). If the cursor's entry is removed, the listing ends, and it still reports itself as complete.

**Scenario on that model:**

1. Collector C lists `journals/`. Its cursor is on owner X's journal.
2. X releases, which renames its journal to `ended/`.
3. C's listing ends early and skips R's journal, which was present the whole time.
4. C misses R's hold and moves the result R is using.

`holdAll`'s single listing of `leases/` (`store.d:1636–1648`) has the same exposure on the side that checks for marks.

**What follows:**

- ST32 checks flock and no-replace rename, but not listing behaviour, despite §5's claim that ST32 "checks for or rules out" A1–A5.
- §6's exhaustive exploration "on the fake file system" either fails against this model or tests a model whose listings do not behave like the real ones.

On Linux I expect ext4 (hash cookies), xfs, btrfs (index order) and tmpfs (cursor dentries) to satisfy A3. APFS I could not establish (see the last section).

**Fix (any of):**

- Make the protocol tolerate skipped entries: repeat the listing of `journals/` and `leases/<key>/` until two listings in a row agree, or until the directory's change time is the same before and after.
- Or make A3 a per-backend property with a real-backend test on each supported OS, and change MemVfs (or add a mode) to match it.
- In either case, reconcile A3 with VFD3.

### 3. Major: naming a condemned generation by `<device>-<inode>` is not stable over time (ST23–ST25; response to review-1 finding 5)

The response says "an inode cannot be reused while compared". That holds only while a handle is open. A condemnation file persists with no handle.

**(a) Inode reuse condemns a healthy generation:**

1. A collector moves condemned G and crashes before it removes the condemnation (ST25, line 400).
2. Garbage collection deletes G from `trash/`. On ext4 or xfs, G's inode number is freed and can be reused.
3. G′ is published at `results/K` with the same inode number. ST7 does not block it, because no generation is in place at that moment.
4. Every lookup now reports G′ `corrupt`. The next eviction collects it first.

**(b) A device-number change brings a corrupt generation back:**

- `st_dev` is not stable across reboots: btrfs anonymous subvolume devices, dm/LUKS minor numbers that depend on unlock order, NVMe numbering.
- After such a reboot, every condemnation looks stale (ST24, line 395), so a corrupt generation is served again until a 1-in-64 sample catches it.

**Also:**

- Replacement is not told to remove the condemnation; ST25 names only eviction and garbage collection.
- Nothing creates `eviction-due` when something is condemned. A store under its bound with no new publications can keep a condemned generation indefinitely, because `ci` evicts only after a publication or while a marker exists (graph_driver.d:2479).

**Fix:**

- Write a random generation id into `record` at staging and name condemnations `.condemned-<id>`. Lookups and borrows already parse the record.
- Remove the condemnation before removing the mark (M4).
- Make condemnation create `eviction-due`.

### 4. Major: the whole-run record and BGS3 adoption serve condemned generations, and BGS12 contradicts BGS6

**Fast path (BGS12) ignores condemnations:**

- The fast path "checks that no other process marks it" (SPEC.md:1332–1334). Its facts check `results/K` by identity only (SPEC.md:1307–1311).
- Condemning G creates a file in `leases/K/` and changes nothing that is a fact. So a condemned G keeps being served to every later fast-path run.
- Each of those runs re-holds K, so G may never become free (D2's "until its holders release it").

**BGS12 still says the old thing:**

- SPEC.md:1351–1352: "The lookup of a sampled result that did not match rehashes it, so BGS6 moves it to `trash/`."
- That contradicts BGS6 (SPEC.md:1108–1111) and ST23 ("must not move it").

**BGS3 adoption takes a corrupt winner:**

1. A publisher passes ST7's check.
2. Another process condemns G.
3. The publisher's no-replace rename fails.
4. BGS3 (SPEC.md:973–975) says the loser "continue[s] from the published entry's outputs". It throws away its own correct bytes and adopts G. Nothing requires the loser to perform a lookup or check condemnations first.

**Fix:**

- The fast path lists `leases/<key>/` for condemnations after its single append, and a condemned key makes the run fall back to ordinary lookups.
- Rewrite SPEC.md:1351 to say the result is condemned, not moved.
- Adoption performs a full ST11/ST16 lookup of the winner. If the winner is `corrupt`, the loser keeps its outputs private for the run.

### 5. Major: an owner can keep acting after ST4 already says it is dead (ST14 close order, A4)

**Close-order scenario:**

- ST14 closes by "releases, then removes the owner file, then closes its descriptor" (memory-model.md:303–304).
- ST4 says "absent: dead".
- If another thread of the same owner is mid-collection when close starts:
  1. Lookups elsewhere ignore its mark.
  2. That thread then performs the move (M3) on a held generation.
- If that thread is mid-publication instead:
  1. Garbage collection elsewhere judges the owner dead and runs `removeTree` on its staging entry.
  2. Meanwhile the thread renames that entry into `results/K`.
  3. `removeTree` keeps deleting through its handle, leaving an incomplete published generation.
- The proof's step "C is alive while it acts (it performs M3)" (line 494) assumes this cannot happen. In the current code the in-run evictor is a daemon thread with its own store (run_resources.d:1271–1285).

**A4 is also false as stated** (lines 529–531):

- `flock(LOCK_UN)` on any duplicate releases the lock.
- An explicit `close` by code in the owner's own process releases it.
- A child created by `fork` without `exec` keeps the lock after the parent dies. That direction only errs towards "alive".

**Fix:**

- Add a rule and an assumption: an owner performs no store operation after its owner file is removed or its descriptor closed, and close must first stop every in-flight hold, publication and collection.
- Restate A4 accurately.
- Add the close-during-collection case to the ST4 and ST14 tests.

### 6. Major: within one owner, the handshake is one-sided (ST11 step 2, ST18, §5 "Own holds")

- A lookup ignores marks of "itself" (ST11, line 272). Eviction counts its own holds "without reading a file" (line 515).
- **Scenario:** inside one owner, the eviction thread marks K and reads the in-memory hold set. Then the lookup thread adds K and skips its own mark. Eviction moves G while the lookup uses it.
- Neither side "writes before it reads" across both channels.
- Current code avoids this only by accident: `ci`'s evictor opens a separate store, and `repo-stats` serialises everything under a mutex (store_cache.d:236–244). BGS5's "in a task of its own" does not forbid a same-owner implementation.

**Fix:**

- A lookup treats its own owner's eviction marks as marks. Only a replacement's own publication is exempt.
- Or require that an eviction never shares an owner with concurrent lookups.
- Add this to the proof and the tests.

### 7. Major: ST32 cannot enforce "one kernel", and its checks miss known bad cases

**One kernel is not enforceable:**

- ST32's tests (exclusive flock, no-replace rename, directory rename) are run inside one kernel. They pass on virtiofs, 9p or FUSE bind mounts that a VM shares with its host (for example Docker Desktop on macOS), where flock does not exclude across the two kernels.
- "Not a network file system" is a denylist. The code already uses an allowlist for a related purpose (`localTimestamps`, graph_driver.d:1800–1832).

**overlayfs:**

- Renaming a directory that came from a lower layer fails with `EXDEV`. ST32 probes only freshly created upper-layer directories, so a store pre-seeded in an image layer passes the check and then fails on eviction moves. The spec does not say what eviction does on that failure.
- A host process using the upper directory directly and a container using the overlay mount get different inodes, so their flocks do not conflict.

**macOS:** A1–A5 are tested "on Linux" only (line 582), yet macOS is not excluded.

**Fix:**

- An allowlist of filesystem types per OS (ext4, xfs, btrfs, tmpfs, apfs; overlayfs only if its rules are spelled out).
- Real-backend tests of A1–A5 on macOS.
- An explicit rule for move failures in eviction: skip the key and report it.

### 8. Major: ST31's durability claim is false on macOS and does not cover the records the graph relies on

**macOS:**

- The VFS flushes with plain `fsync` (event-horizon-sys/sys/vfs.d:515).
- On APFS, `fsync` does not flush the drive's write cache. Only `F_FULLFSYNC` does, and it is much slower.
- So "complete or absent after a power loss" does not hold on macOS. D3's 5 % threshold was never measured on it.

**Coverage:**

- ST31 flushes generations only.
- Manifest lists, digest records, `fast/` records and condemnations need either a flush or a guarantee that a truncated file is detected (an `end` trailer or checksum) and treated as a miss. Only result records are required to end with `end` (SPEC.md:1117–1119).
- "Complete or absent" also assumes that metadata reaches disk in order (the move to `trash/` before later deletions), which POSIX does not promise.

**Fix:** use `F_FULLFSYNC` on Darwin, or narrow the claim per OS; require a trailer on every record file; measure D3 on ext4, btrfs and APFS before accepting ST31.

### 9. Major: the verification plan cannot falsify several rules, and key tests are missing (§6)

**Infeasible on today's code:**

- The VFS layer has no flock, no `statfs`, and no model of process death; a grep for flock and statfs over `libs/base` and `libs/store` finds nothing.
- So the tests named for ST3, ST4, ST28 and ST32 "on MemVfs", and the exhaustive exploration, need new modelling. MemVfs's listings also contradict A3 (finding 2).

**Too narrow:**

- The exhaustive exploration has only one lookup, one publisher and two collectors. It leaves out:
  - garbage collection of a dead owner;
  - release and journal rotation;
  - condemnation;
  - a same-owner evictor;
  - borrows;
  - failed appends.

**Missing tests:**

- a short append followed by a later append (finding 1);
- close while a collection is in flight (finding 5);
- condemnations after inode reuse and after a `st_dev` change (finding 3);
- the fast path, and BGS3 adoption, meeting a condemnation (finding 4);
- garbage collection removing `.new-X` between its creation and its lock, so the rename fails and registration retries;
- a collector killed between the move (M3) and removing the condemnation;
- a v7 collector collecting v6 while a v6 run opens it (finding 10).

**Too weak:**

- ST29's test ("the layout version is 7") cannot fail.
- ST31's call trace cannot show durability.
- ST32 is tested only on a fake file system, never by real detection.

### 10. Minor: review-1 finding 13 is fixed only for layouts 7 and later; BGS10 still judges layout liveness by process id

- ST29 has a v7 binary collect v1–v6 by "that layout's own rules". Those rules rename the layout aside and then try to rename it back (`store.d:2890–2896`).
- That is exactly the case the review-1 verification confirmed: an older revision running while a newer one collects its layout. It is most likely during the v6→v7 transition.
- BGS10 (SPEC.md:1253–1256) also keeps "whose clock probe names a live process" with no carve-out for layout 7, against D1 and ST2. It does not say how a v7 collection's leftover aside is recognised and removed.

**Fix:** never rename back; leave the aside in place and report it. Scope the process-id rule to layouts before 7. Name and reclaim v7 asides without liveness checks, since the exclusive lock was held when they were made.

### 11. Minor: ST11's wording makes every lookup of a never-marked key a miss, and the `leases/<key>/` directory lifecycle is unspecified

- ST11 says "cannot list the directory" → miss (lines 277–278). Read literally, `ENOENT` on `leases/K/` counts too.
- The code treats a missing directory as "no mark" (`store.d:2218–2220`).
- The spec never says that creating a mark or lease file creates the directory, or that unmarking removes it only when empty and the creator retries if it vanishes. The code does both (`store.d:2180–2206`, 1578–1588).

**Fix:** make a missing directory mean "no mark", and state the create, remove and retry rules.

### 12. Minor: the layout lock (ST28) has gaps

- ST28 has every opener, read-only ones included, create `v<N>.lock` "if it can" (lines 427–434). That contradicts §2's "Read operations never write" and the same rule's last sentence.
- The lock descriptor is not required to be close-on-exec, so a long-lived child can pin the layout forever.
- The top directory is hard-coded, but `repo-stats` opens stores under its own root (`cli.d:160–170`).

**Fix:** read-only openers never create the lock; make the descriptor close-on-exec; define the top directory as the directory a store is opened in.

### 13. Minor: ST10's "Growth is never lost" overclaims

**Scenario:**

1. An eviction claims the marker made before a publication.
2. That eviction finishes before the publication's rename.
3. The publisher crashes after the rename but before re-creating `eviction-due`.

The growth is lost. "Removes a dead owner's claim" (BGS5) also drops the signal of an eviction that never finished.

**Fix:** say "except a crash in that window", or have a dead owner's claim be turned back into `eviction-due` rather than removed.

### 14. Minor: eviction must read the record of the generation it actually moves (ST19, ST21)

**Scenario:**

1. Eviction picks K by G's recency and record.
2. G′ is installed before eviction marks K.
3. Eviction writes G's digest record and moves G′.

The result is a stale digest record and wrong LRU order; it is not a safety violation.

**Fix:** apply ST19's rule to eviction: read the record by a borrow under the mark and match identity.

### 15. Minor: ST8 is not enforced

Nothing stops a later writer from changing published bytes through the run's symlinks, or through a hard link created after publication.

**Fix:** publish files mode `0444`, as Nix does. Directories cannot simply be made read-only: Linux requires write permission on a directory to move it to another parent.

### 16. Minor: orphaned consumers and "death is permanent"

- Codex finding 3's last sentence (a parent dies while a child still opens inputs) is not answered. Its holds vanish, and eviction may move the child's inputs.
- State that a dead owner's consumers lose their guarantee and that their outputs are never published.
- "No owner name is ever reused" is probabilistic (128-bit random names), not absolute. Checkpoint/restore (CRIU) breaks "death is permanent".

### 17. Minor: ST26's "at most once per key per journal" dates a late use at its first use

That brings back, for long-lived owners, the error D4 cites as the reason for timed use lines. Allow another `U` line when the last one is older than some interval.

## Checked and found correct

- **The §5 handshake for two distinct live owners**, given A1–A5, owner quiescence and complete lines. The case split on when M2 starts is right. Mark removal (M4) comes after the move (M3) in time, which closes the "mark removed before the check" case. Two collectors need no lock between them. The publisher's install and a replacement keeping its mark until its own entry is in place both work.
- **ST3 registration** (`.new-`, lock, then a no-replace rename): no window where an owner file is visible but unlocked.
- **Garbage collection removing a `.new-` file it can lock**: safe, because the owner's rename then fails and it retries.
- **flock semantics** on Linux local filesystems and macOS: per open file description, so two stores in one process exclude each other (D1), and they work across PID and mount namespaces on one kernel.
- **ST15's borrow:** an open handle plus a final identity check plus a one-way `trash/` (ST20) proves the generation stayed in place. The combined-observation rule closes review-1 finding 8.
- **Review-1 responses:** 1, 2, 7, 9, 11, 12, 14 and 15 close the scenarios they describe, apart from the caveats above. The probe-race rejection in 17 is justified: it costs only a recoverable miss, and BGS5 now says so. Finding 6 is fixed for distinct owners, but see finding 6 above.
- **Fold races** affect only eviction order, as BGS5 says.
- **BGS2, BGS4, BGS5, BGS7 and BGS13** match ST7–ST22, apart from BGS12 and BGS3 (finding 4) and BGS10 (finding 10).

## Not verified

- **APFS listing behaviour under concurrent changes (A3), and whether an APFS listing ever skips entries.** HFS+ had such problems; I have no source for APFS.
- **overlayfs directory inode numbers** when layers are on different filesystems without `xino`.
- **ZFS no-replace rename support.**
- **Whether `D`'s runtime can run a `Store` destructor on a daemon thread during shutdown**, the concrete trigger for finding 5.
- **The upstream grounding claims** behind review-1 finding 19.
- **Whether `ci run` or `ci build` hand out artifact paths inside `results/`** that outlive the run's holds.
