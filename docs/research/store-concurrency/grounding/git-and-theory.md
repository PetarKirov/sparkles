# Git's object store, and the theory of safe reclamation, measured against the sparkles store

## Changelog

- 2026-12-04, corrected after review 1 (finding 19): B5 said `Weak::upgrade`
  is "our lookup exactly". It binds one allocation, while a store key can
  resolve to a later publication of the same key; the analogy now holds only
  per generation.

Sources and how to read the citations:

- **Git**: `/home/zlx/code/repos/c/git` at `566b6997dd4710b625c0882cf10a7443bf52d183`
  (v2.98.0-rc0, 2026-11-30). It is a blobless, sparse, shallow clone, so files
  were read with `git show HEAD:<path>` (copies in `gitsrc/` next to this file).
  Citations are `path:line` at that SHA.
- **Sparkles**: spec `docs/specs/build-primitives/build-graph/SPEC.md` and code in
  `/home/zlx/code/repos/mine/sparkles-graph-canon` at `e1d985ae968adb64ab13d4b715bad7ac12b711c1`.
- **POSIX / Linux**: quotes were fetched from pubs.opengroup.org (POSIX.1-2024) and
  man7.org on 2026-12-04, and are marked **[fetched]**.
- **Papers**: cited by author, title and year **from memory** (none were re-read
  for this report). Details that come from memory are marked **[memory]**.

---

## Part A — Git's object store

### A1. Layout

- Objects are **content-addressed** by their hash. There are two forms:
  - loose objects: `objects/xx/yyyy…`, one zlib file each;
  - packs: `objects/pack/pack-<hash>.{pack,idx,rev,bitmap,keep,promisor,mtimes}`.
- An object's bytes never change once written, because the name is the hash.
- What changes is **where an object lives**: `repack` copies objects into new packs
  and deletes the old ones, and `prune` deletes loose objects.
- The **roots** are refs, reflogs, the index of every worktree, detached HEADs,
  rebase state, and optionally the output of `gc.recentObjectsHook`
  (`reachable.c:302-345`, `Documentation/config/gc.adoc:140-153`).

### A2. Publication

- A loose object is written to a temp file, then published by `link(tmp, final)`.
  If linking fails it falls back to `stat` plus `rename` (`object-file.c:392-455`).
- `link` cannot overwrite an existing file, so the **first producer wins**.
  This is the same rule as our BGS3.
- The loser runs `check_collision` to compare the bytes.
- If the destination **disappears in the middle of that comparison**, Git retries
  up to 5 times (`CHECK_COLLISION_DEST_VANISHED`, `object-file.c:327,346,441-444`).
  That retry is Git's own code admitting that prune can delete an object while a
  writer is publishing it.
- Before writing at all, the writer calls `odb_freshen_object`
  (`odb/source-loose.c:959`). If the object already exists, Git **touches its
  mtime instead of writing it again**, and drops the temp file.
- Ref updates use `<ref>.lock`, created with `O_CREAT|O_EXCL` and then renamed
  into place (`lockfile.h:9-30`, `tempfile.c:142`).
  - "lockfiles only block other writers. Readers do not block, but they are
    guaranteed to see either the old contents … or the new contents"
    (`lockfile.h:27-30`).

### A3. Reader protection: time instead of roots

Git has **no reader registry**. The `git gc` NOTES say so directly
(`Documentation/git-gc.adoc:157-174`):

> when 'git gc' runs concurrently with another process, there is a risk of it
> deleting an object that the other process is using but hasn't created a
> reference to. … Git has two features that significantly mitigate this problem:
>
> 1. Any object with modification time newer than the `--prune` date is kept,
>    along with everything reachable from it.
> 2. Most operations that add an object to the database update the modification
>    time of the object if it is already present so that #1 applies.
>
> However, these features fall short of a complete solution, so users who run
> commands concurrently have to live with some risk of corruption (which seems
> to be low in practice).

The pieces that make this work:

- **Grace period.** `gc.pruneExpire` defaults to `2.weeks.ago`
  (`config/gc.adoc:97-107`). `prune_object` keeps any unreachable loose object
  whose `st_mtime > expire` (`builtin/prune.c:88-109`). Stale temp files follow
  the same rule (`builtin/prune.c:31-55`).
- **Keeping descendants of recent objects.** `mark_reachable_objects` walks from
  the roots, then adds every _recent_ unreachable object as an extra starting
  point and walks again (`reachable.c:347-354`, `obj_is_recent`
  `reachable.c:183-191`). So a new commit that points at an old tree keeps that
  tree alive.
  - This arrived in Git 2.2: "The logic 'git prune' uses is more resilient
    against various corner cases" (`Documentation/RelNotes/2.2.0.adoc:50`).
  - That it was Jeff King's 2014 "prune-mtime" series is **[memory]**.
- **Freshening.**
  - Loose objects: `utime(path, NULL)` (`object-file.c:71-99`).
  - Packed objects: Git touches **the whole pack**'s mtime once per process
    (`odb/source-packed.c:628-653`).
  - An object in a **cruft pack is never freshened in place**
    (`if (e.p->is_cruft) return 0;`). The caller then writes a fresh loose copy
    instead.
  - Contract (`object-file.c:86-91`): a return of 0 means "you should not assume
    that it is safe to skip a write of the object (it either does not exist on
    disk, or has a stale mtime and may be subject to pruning)".
- **External roots hook.** `gc.recentObjectsHook` prints object ids that are
  treated as "now" (`config/gc.adoc:140-153`). This is the only place Git lets
  an outside party add a keep-alive. It is pulled when gc runs, not pushed by
  the holder.
- **`.keep` packs: an explicit pin made before publication.**
  - `index-pack --keep` creates the `.keep` _"before moving the index into its
    final destination"_ (`Documentation/git-index-pack.adoc:63-76`). This stops
    a concurrent `repack` from deleting the new pack before refs point at it.
  - `fetch` writes `--keep=fetch-pack <pid> on <host>` (`fetch-pack.c:945-953`).
    It deletes the `.keep` only after `store_updated_refs` returns
    (`builtin/fetch.c:1463-1471`, `transport.c:1708-1718`), and also on exit or a
    signal (`builtin/fetch.c:219-235,2551-2552`).
  - `unlink_pack_path` refuses to remove a pack that has a `.keep` unless forced
    (`packfile.c:357-383`).
  - `--pack-kept-objects` duplicates objects rather than delete kept packs,
    _"safe to use when there are concurrent pushes or fetches"_
    (`git-repack.adoc:231-238`).
- **Quarantine.**
  - `receive-pack` writes incoming objects to a temporary objects directory and
    moves them into the store only after `pre-receive` succeeds
    (`git-receive-pack.adoc:257-280`).
  - The moved files are newly written, so they are fresh. The grace period then
    covers the gap before the refs are updated. That last step is my inference;
    I did not read the migrate code.
- **Deletion order for packs.** `unlink_pack_path` deletes
  `.idx, .pack, .rev, .keep, .bitmap, .promisor, .mtimes` in that order.
  - Readers check the auxiliary files _before_ the `.pack`. So a reader either
    sees a consistent snapshot or finds the `.pack` missing
    (`packfile.c:720-733`).
  - This is a hand-built ordering argument, the same shape as our
    "lease, then check the mark" argument.
- **Open files outlive unlink.** A reader that already has a pack `mmap`ed keeps
  it after `repack -d` unlinks it. That is POSIX unlink semantics.
  - That Git rescans `objects/pack` and retries when an object goes missing
    (`reprepare_packed_git`) is **[memory]**; I did not read it at this SHA.

### A4. Read rights vs keep-alive rights

- **A reader of a Git repository needs no write access, and it gets no
  protection.** Its only safety is the grace period.
- Anyone who can _write_ objects keeps them alive simply by writing (freshening).
- Anyone who can write `objects/pack/*.keep` can pin a whole pack.
- Anyone who can edit the repository config can add a recent-objects hook.
- **There is no "hold without write" right.**
- **Alternates** (`objects/info/alternates`) let a repository borrow another's
  objects read-only. `git prune`'s own docs warn that the lending repository
  must be pruned _with the borrower's refs passed as extra heads_
  (`git-prune.adoc:62-68`): `git prune $(cd ../another && git rev-parse --all)`.
- So keeping objects alive for read-only borrowers is **manual and
  out-of-band**. This is exactly the gap our read-only store has.

### A5. Liveness of holders

- **`gc.pid`** (`builtin/gc.c:420-484`) is a lease with a time limit:
  - its content is `<pid> <hostname>`;
  - another gc backs off only while the file is younger than **12 hours**, and
    either the host differs or `kill(pid, 0)` succeeds or returns `EPERM`;
  - the comment: "be gentle to concurrent 'gc' on remote hosts". Including the
    **hostname** is deliberate, because the repository may sit on NFS.
  - It serialises **gc against gc only**. It does not protect any reader or
    writer.
- **`objects/maintenance.lock`** (`builtin/gc.c:1400-1444`) also serialises
  maintenance against maintenance only.
- **Stale ordinary locks are never broken automatically.**
  - `core.lockfilePid` (`config/core.adoc:358-367`, `lockfile.c:112-140,261-292`)
    writes a `~pid.lock` file _for diagnostics only_.
  - The message even says the lock "may be stale (PIDs can be reused)".
- **Stale `.keep` files left by a crashed fetch are never reclaimed.** The
  `pid on host` text exists so that a human can grep for it
  (`git-index-pack.adoc:71-76`).

### A6. Recency and eviction

- There is no LRU and no size bound. Git keeps everything reachable and expires
  what is unreachable by age.
- "Use" means **writing** an object again (freshening). **Reading never counts.**
- Recency is coarse for packs: one mtime covers every object in the pack.
- `gitformat-pack.adoc:629-642` explains why cruft packs needed a per-object
  `.mtimes` file:

  > If these unreachable objects were written into one big pack, then either
  > freshening that pack … or creating a new pack of unreachable objects would
  > cause the pack's mtime to get updated, and the objects within it would never
  > leave the expiration window.

  This lesson applies directly to our journal-mtime recency; see L5.

### A7. GC algorithm and concurrency

- `git gc` (`git-gc.adoc`) runs `pack-refs`, reflog expiry, `repack`, `prune`,
  `worktree prune` and `rerere gc`.
- `prune` is a **concurrent mark-and-sweep with no write barrier**:
  1. It walks the reachable graph **once, lazily, on the first candidate**
     (`perform_reachability_traversal`, `builtin/prune.c:57-71`).
  2. Then, for each loose object: is it reachable? `lstat` it; if old,
     `unlink` it (`builtin/prune.c:83-109`).
- The roots are a snapshot taken at the start of the walk. A ref created later
  is invisible to that walk.
- **Cruft packs** (Git 2.37, `RelNotes/2.37.0.adoc:51-53`;
  `gitformat-pack.adoc:611-690`):
  - `repack --cruft` writes all reachable objects into one pack, and every
    unreachable but still-in-grace object into a cruft pack with a per-object
    `.mtimes` file.
  - Objects that are both recent _and not in a kept pack_ are starting points
    for the walk.
  - The kept packs are "exactly the set of packs which will not be deleted by
    the repack" (`gitformat-pack.adoc:663-674`).

### A8. Corruption and crash recovery

- The object name _is_ the checksum, so `fsck` finds corruption.
- Temp files (`tmp_obj_*`, `.tmp-*` packs) are removed by `prune` once older
  than the grace period (`builtin/prune.c:31-55,197-201`).
- A torn loose object is never visible, because of `link`/`rename`.
- A **lost** object, deleted by gc while a ref to it was being made, is plain
  repository corruption. Git does not repair it; it has to be re-fetched.

### A9. Known races

1. **Check-then-delete in prune.** `prune_object` calls `lstat`, compares the
   mtime, then calls `unlink` (`builtin/prune.c:94-108`).
   - A writer that freshens _between_ the `lstat` and the `unlink` believes the
     object is safe, but it is deleted anyway.
   - Its next step, writing a ref, then corrupts the repository.
2. **Resurrection after the walk.** A process that creates a ref to an _old_
   unreachable object after the walk finished, without writing that object
   (`git update-ref`, `git branch x <old-sha>`), loses it.
   - Freshening happens only on _write_, so storing a reference does not
     protect the target.
   - This is the classic lost-object problem of concurrent tracing GC; see B4.
3. **The destination vanishes while the loser compares bytes**
   (`object-file.c:441-444`). Git handles it by retrying.
4. **A long-running reader** that reads an unreachable object for more than
   two weeks without writing it is unprotected. In Git this rarely matters,
   because readers mostly read reachable objects.
5. **Clock skew.** The grace period compares the client's `time(NULL)` with an
   mtime set by the server's clock on NFS.
   - `gc.pid` uses `time(NULL) - st.st_mtime` too (`builtin/gc.c:463`).
6. I found **no test** in `t/t5304-prune.sh`, `t/t6500-gc.sh`,
   `t/t7704-repack-cruft.sh` or `t/t5329-pack-objects-cruft.sh` that exercises
   gc running _concurrently_ with a writer. The tests check expiry and
   freshening one step at a time (for example `t7704:243-330`, "cruft with
   freshened objects").

### A10. Assessment: is time instead of roots right for our store?

**What it buys:**

- **Readers write nothing.** That is exactly what a read-only store
  (`ci cache explain`, another user, a read-only bind mount) needs.
- No holder files, no pid checks, nothing to clean up after a crash.

**Why it does not fit as our main mechanism:**

1. **Our readers are long and our objects are not reachable from anything.**
   - Git's grace period works because almost every read is of a _reachable_
     object, and reachability is a real root.
   - Our store has no refs. _Every_ result is "unreachable" in Git's sense; only
     leases say who needs it.
   - A run can last hours. A grace period long enough to be safe (days) would
     defeat a 20 GiB LRU bound. A short one is unsafe.
2. **Git's own docs call it incomplete** ("users who run commands concurrently
   have to live with some risk of corruption").
   - For Git a lost object is rare and visible.
   - For us a wrong eviction is worse: a lookup could mix bytes from two
     nondeterministic producers under one key (BGS3) if it read across an
     evict-and-republish.
3. **Freshening mixes up "keep alive" and "recently used".** That is the
   cruft-pack lesson (A6), and it is the same confusion the
   "holding is not using" proposal is trying to undo.

**What to borrow anyway:**

- **The fallback.** Use time only for parties that have no right to hold
  anything: a read-only reader is protected by "nothing younger than T is
  evicted", _plus_ a read protocol that turns an eviction into a clean miss and
  never into wrong data (L2).
- **Pin before publishing** (`.keep` before the index is renamed, quarantine
  before refs move). We already do this: "Publication leases its key before it
  renames" (BGS4).
- **Hostname in the holder's identity** (`gc.pid`). See L1; we lack it.
- **Never break someone else's lock on a pid alone** (`core.lockfilePid`'s
  "PIDs can be reused"). Our design keeps a holder alive when its pid is reused,
  which is the safe direction. Keep it that way.

---

## Part B — Theory: reclamation and reference capabilities, mapped to the store

### How the store maps onto memory reclamation

| Memory-reclamation term                | Sparkles store                                                                               |
| -------------------------------------- | -------------------------------------------------------------------------------------------- |
| shared object                          | `results/<key>/` (immutable once published)                                                  |
| a reader's protection slot             | a line in `holders/<holder>` (its journal), or `leases/<key>/<holder>` when the disk is full |
| reader: announce, then validate        | `find`: `lease(key)`, then `markedByOthers(key)`, then `identityOf` (`store.d:912-930`)      |
| "retire" (logical removal)             | `leases/<key>/.moving-<holder>` mark                                                         |
| reclaimer: scan everyone's slots       | read every live journal, skip held keys                                                      |
| free                                   | rename into `trash/`, later delete                                                           |
| a thread's quiescent state / epoch end | a journal moved to `ended/` (ending leases), or the process exiting                          |
| a dead thread                          | a holder for which `holderRuns` is false                                                     |

### B1. Hazard pointers

Source: Maged M. Michael, _Hazard Pointers: Safe Memory Reclamation for
Lock-Free Objects_, IEEE TPDS 15(6), 2004 **[memory]**.

**The rule.**

- Reader:
  1. read pointer `p` from the shared location;
  2. **store** `p` into its own hazard slot;
  3. **full fence (store→load)**;
  4. **re-read** the shared location. If it no longer equals `p`, retry.
     Only now may it use `p`.
- Reclaimer:
  1. unlink the node, so it is unreachable for new readers;
  2. fence;
  3. scan every hazard slot;
  4. free the node only if no slot holds it.
- This is the store-buffer (Dekker) pattern. With the fence on both sides,
  "reader validated" and "reclaimer scanned and saw nothing" cannot both
  happen. At least one side sees the other's write.
- The bound: any number of retired-but-held nodes may wait, but a stalled
  reader blocks only the nodes it holds.

**Our version.** The two sides each write their own record and then read the
other's:

| Side     | Writes first                                                 | Then reads                                                                                                    |
| -------- | ------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------- |
| Lookup   | appends a line to its journal (`lease`, `store.d:1526-1540`) | `opendir`/`readdir` of `leases/<key>` (`markedByOthers`, `store.d:2216-2233`), then `stat` of `results/<key>` |
| Eviction | creates `.moving-<holder>`                                   | reads every journal                                                                                           |

The mark plays the role of "unlink from the structure". Lookup's check for the
mark _and_ for the entry plays the role of the re-read that validates.

The ABA problem (a freed node re-used for a _different_ object) is mostly
harmless here: a key always names an equal result. The one exception is a
nondeterministic action. There, the lease (which blocks eviction) plus BGS6's
"move only the entry examined, by its identity on its device" is what makes it
safe.

**What the condition needs from the file system: each syscall must be
linearizable.** Every write must take effect at a moment before it returns.
Every read must reflect everything that finished before it started.

- **Regular-file data:** POSIX `write()`: "If a read() of file data can be
  proven (by any means) to occur after a write() of the data, it must reflect
  that write()" **[fetched]**.
  - "Proven by any means" includes plain real-time order. That is exactly the
    fence the hazard-pointer argument needs.
  - Linux buffered writes copy into the shared page cache before returning, so
    a read that starts later sees them **[memory]**.
  - Reads that _overlap_ a write may see part of it. Linux does not fully honour
    POSIX 2.9.7 atomicity between read and write on regular files **[memory]**.
  - The spec already handles that case: "a line not yet ended by a line break
    is no lease", and the lookup that was writing it meets the mark anyway.
- **Directory entries:** creating an entry is serialised under the parent
  directory's lock, and a fresh `opendir` sees any entry created before it
  **[memory, Linux VFS]**.
  - POSIX only promises this for entries created _before_ `opendir`: "If a file
    is removed from or added to the directory after the most recent call to
    opendir() or rewinddir(), …" whether `readdir` returns it is unspecified
    **[fetched]**.
  - So **each check must `opendir` again after its own write**.
  - The code does: `markedByOthers` calls `v.walk("leases/" ~ key)` on every
    lookup.
  - The evictor's listing of `holders/` may miss a holder created _after_ its
    `opendir`. That is safe, because such a holder's lease, and its later check
    for the mark, both come after the mark was made.
  - Keep it that way: **never cache a listing of `leases/<key>` or `holders/`
    across the write that has to come before it.**
- **`rename`:** "a directory entry named new shall remain visible to other
  threads throughout the renaming operation"; the rationale says the action
  must "be atomic" **[fetched]**. That is what makes BGS2 publication and the
  move into `trash/` single, all-or-nothing steps.
- **Verdict on one local file system: met.** The `holders/` side is
  conservative too: a journal that cannot be read counts as held.

**What breaks on NFS:**

- The man page says "The NFS protocol is not designed to support true cluster
  file system cache coherence", and "If absolute cache coherence among clients
  is required, applications should use file locking" **[fetched, nfs(5)]**.
- Only **close-to-open** consistency is promised.
- **Attributes are cached for 3 s or more** (default `acregmin`); **directory
  attributes for 30 s or more** (default `acdirmin`); and by default
  `lookupcache` treats cached entries, including "not found", as valid
  **[fetched]**.
- So:
  - the evictor's check "did the journal's length change?" (through a handle it
    keeps open) can be stale;
  - lookup's `readdir(leases/<key>)` can come from a stale cache;
  - **both sides can miss each other.** The hazard-pointer guarantee is gone.
- Also:
  - `O_APPEND` "may lead to corrupted files on NFS" when several processes
    append at once. That is harmless for us, since each journal has one writer
    **[fetched, open(2)]**.
  - `O_EXCL` works only on NFSv3 or later **[fetched]**.
  - mtimes come from the server's clock.
  - pid checks are meaningless across hosts (L1).
- **Locks repair the coherence.** Taking an `fcntl`/`flock` lock makes the
  client revalidate its caches **[memory; nfs(5) recommends locking]**.

### B2. Epoch-based reclamation (EBR)

Sources: Keir Fraser, _Practical Lock-Freedom_, PhD thesis, Cambridge 2004
(UCAM-CL-TR-579) **[memory]**; also Hart, McKenney, Demke Brown and Walpole,
_Performance of Memory Reclamation for Lockless Synchronization_, JPDC 2007
**[memory]**.

**The rule.**

- There is one global epoch `E`.
- A thread entering a critical section announces "I am active, in epoch `e`"
  (a store, then a fence).
- A retired node goes on epoch `e`'s list.
- `E` advances only when every _active_ thread has announced the current epoch.
- Nodes retired two epochs ago are then freed.
- Readers pay one announcement per critical section, not one per object.
- But **one stalled thread blocks all reclamation**: the bound is lost.

**Our version.**

- Per-key leases are hazard pointers, not epochs.
- But the _duration_ is epoch-like: a lease lasts "until its run ends" (BGS4),
  or until the process ends its leases (journal moved to `ended/`). So a run is
  one long critical section.
- The difference that matters: an EBR stall blocks **everything**, while a
  stalled `ci` holds only **the keys it leased**. Hence "leased overshoot" in
  BGS5 rather than a stuck collector.
- That is the right choice for processes that can hang for hours under a
  debugger.

**If an epoch-like scheme were ever wanted** (for example, so a holder could
write one line instead of thousands): a holder would write "my epoch = N" once,
and eviction would only delete entries retired before the oldest live epoch.

- That costs liveness: one long-lived or wedged process blocks every eviction.
- It would also need retired entries to sit in `trash/` until then. Today trash
  is emptied right away, because the lease check comes first.
- **Not recommended.**

### B3. RCU

Sources: McKenney and Slingwine, _Read-Copy Update: Using Execution History to
Solve Concurrency Problems_, PDCS 1998 **[memory]**; Linux
`Documentation/RCU/whatisRCU.rst` **[memory]**.

**The rule.**

- Readers write nothing (`rcu_read_lock` is nearly free).
- The updater:
  1. publishes the new version (`rcu_assign_pointer`, a release store);
  2. unpublishes the old one;
  3. waits a _grace period_ until every reader that existed before the
     unpublish has passed through a quiescent state;
  4. frees the old version.
- Readers must not block or hold references across a quiescent state.

**Our version: the natural model for read-only readers.**

- The publishing `rename` is `rcu_assign_pointer`.
- The move into `trash/` is the unpublish.
- **Deleting `trash/` is the free.** Today that happens at once (BGS5) or at the
  next gc.
- There are two RCU-style options for a reader that cannot write.

**Option 1: let the kernel do the counting.**

- A file that is already open survives `unlink`. The kernel reference-counts
  inodes per open file.
- So a reader that **opens the entry's directory once (`O_DIRECTORY`)** and then
  reaches every file with `openat` relative to that handle reads the _old_
  version consistently, even after the entry was moved to `trash/`.
- When `trash/` is deleted, its next `openat` fails with `ENOENT`. That is a
  clean miss, **never another producer's bytes**.
- The validation step that hazard pointers need becomes: after reading,
  `fstat(dirfd)` must match `statat(results/<key>)` by device and inode;
  otherwise, treat it as a miss.
- This is what Git's pack-deletion order gets with more effort (A3).

**Option 2: a real grace period.**

- The evictor deletes `trash/<x>` only after every holder that was alive when it
  moved `<x>` has ended.
- Keep the journal-scan at the time of the move as the "snapshot of
  pre-existing readers". A read-only reader still isn't in that snapshot, so
  this alone does not cover it.
- Option 1 is the one that works without writes.

**What RCU needs, and whether we meet it:**

- **Readers must not keep references across a quiescent state.** Here that
  means: never resolve `results/<key>/…` _by path_ more than once per read.
- **Publish ordering** (contents visible before the pointer) is met by the
  `fsync`, then `rename` sequence in BGS2.
  - That ordering is about crash-durability, not visibility. Visibility on one
    machine needs no `fsync`.
  - For durability, also `fsync` the parent directory after the rename: "an
    explicit fsync() on a file descriptor for the directory is also needed"
    **[fetched, fsync(2)]**.

### B4. Reference counting vs tracing

Sources: Bacon, Cheng and Rajan, _A Unified Theory of Garbage Collection_,
OOPSLA 2004 **[memory]**, which shows the two are duals; Dijkstra, Lamport,
Martin, Scholten and Steffens, _On-the-Fly Garbage Collection: An Exercise in
Cooperation_, CACM 1978 **[memory]**; Yuasa, _Real-Time Garbage Collection on
General-Purpose Machines_, JSS 1990 **[memory]**.

**Our design is tracing from roots.**

- The roots are the journals. There is no object graph, so "tracing" is one
  level deep.
- Each candidate to evict is checked against the whole root set. That is a
  hazard-pointer scan, not a mark phase.

**On-disk reference counting** would need an atomic increment and decrement per
holder.

- **`st_nlink` as the counter:** hard-link a sentinel file into the holder's
  directory. The kernel updates the link count atomically.
- **Cost 1:** it needs write access, so it does not help read-only readers.
- **Cost 2:** a dead holder's links still count. You still need pid checks,
  which is the same liveness problem we already have.
- **Cost 3:** directories cannot be hard-linked.
- **Not recommended.**

**Concurrent tracing needs a barrier.** A mutator that stores a reference to an
object the marker has not seen yet ("white") while the marker runs loses that
object, unless one of these is used:

- an **insertion barrier** (Dijkstra): shade the target when storing it;
- a **snapshot / deletion barrier** (Yuasa): new objects count as already seen
  ("allocate black").

Mapped to Git and to us:

- Git's "a recent object and everything it reaches is kept" is _allocate
  black_.
- Freshening on write is a partial _insertion barrier_. It is applied when an
  object is re-written, but **not when a reference to it is stored**. That is
  A9 race 2.
- And the sweep's check-then-`unlink` is not atomic with the barrier. That is
  A9 race 1.
- **Our lease is a full insertion barrier.** Every use (lookup or publish)
  shades the key before touching it.
- The mark-then-scan / lease-then-check handshake closes the check-then-delete
  window that Git leaves open.

### B5. Reference capabilities: Pony and Rust

Sources: Clebsch, Drossopoulou, Blessing and McNeil, _Deny Capabilities for
Safe, Fast Actors_, AGERE 2015 **[memory]**; Clebsch et al., _Orca: GC and Type
System Co-Design for Actor Languages_, OOPSLA 2017 **[memory]**; Jung, Jourdan,
Krebbers and Dreyer, _RustBelt_, POPL 2018 **[memory]**; Rust `std::sync::Arc`
and `Weak` documentation **[memory]**.

**Pony's capabilities**, each defined by what it _denies_ other aliases
**[memory]**:

| Pony  | Meaning                                         | Store analogue                                                                                                                                              |
| ----- | ----------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `iso` | the only reference; read and write; can be sent | a `staging/` entry: private, writable, and consumed by the publishing `rename`                                                                              |
| `val` | immutable; shareable by everyone                | a published `results/<key>`. "No process modifies a published entry" (BGS4)                                                                                 |
| `ref` | mutable; aliases stay in one actor              | a process's own journal (one writer)                                                                                                                        |
| `box` | read-only view; others may mutate               | another process's journal as an evictor sees it: read-only, still growing (hence "parse again when its length changed")                                     |
| `tag` | identity only; no reading or writing            | a result key as the _evictor_ treats it, or as the proposed **Hold** right: it names the object and (in Orca) keeps it alive, without reading or writing it |

- Publication is Pony's `consume` plus `recover`: an `iso` becomes a `val`
  exactly once. The first rename wins, and the loser's `iso` is moved to trash
  (BGS3).
- **In Orca, every reference keeps its target alive, a `tag` included.** So
  Pony's answer to "can you hold without reading?" is yes: holding is the bare
  `tag`.
- Pony has **no weak references**, so it has no "read without holding".

**Rust's ownership model:**

- `&mut T` / `&T` (mutable XOR shared) is staging vs published.
- An `Arc` strong count is a lease.
- **`Weak::upgrade` resembles our lookup, but only in part:** try to raise the
  strong count; if the object is already being dropped, fail. A `Weak` keeps
  nothing alive but can attempt to read. The difference: a `Weak` is bound to
  one allocation, so once that is dropped every later upgrade fails, while a
  store key is a name that can resolve to a later publication (a new
  generation) of the same key. A lookup can therefore succeed on different
  bytes than an earlier lookup saw; the analogy holds only per generation.
- So the right type for a read-only reader is **`Weak`**: reading may fail, and
  must fail cleanly. That is B3's option 1.
- Rust borrows are scoped: a `&T` cannot outlive its owner's guarantee. A
  lease that lasts "until the run ends" is a borrow with a run-length lifetime.
- **Moving a corrupt entry while it is leased (BGS6) is revocation.** Plain
  borrows cannot express it. The capability literature does it with a
  _caretaker_ that can be cut off (Redell 1974; Miller, _Robust Composition_,
  PhD thesis, Johns Hopkins 2006) **[memory]**.
- So BGS6 is correct only because readers treat a vanished file as a miss.
  That again argues for the `openat`-plus-validate read path.

### B6. Capability file handles: Capsicum and WASI

Sources: Watson, Anderson, Laurie and Kennaway, _Capsicum: Practical
Capabilities for UNIX_, USENIX Security 2010 **[memory]**; WASI preview 1
`fd_rights_base` / `fs_rights_inheriting`, which were dropped in preview 2 in
favour of per-descriptor read / write / mutate-directory flags **[memory]**.

- In Capsicum, rights are attached to the file descriptor
  (`cap_rights_limit`: `CAP_READ`, `CAP_WRITE`, `CAP_SEEK`, `CAP_LOOKUP`,
  `CAP_FSTAT`, `CAP_UNLINKAT`, `CAP_RENAMEAT`, `CAP_FLOCK`, …).
- Rights can only be **reduced** (attenuation is one-way).
- Paths are resolved only _beneath_ a directory handle (`openat` with no `..`
  escape).
- **`CAP_WRITE` without `CAP_SEEK` gives append-only writes** **[memory]**.
  That is exactly the right shape for a lease journal.

**Our code is already shaped this way.**

- `Store` is parameterised over a directory handle with type-level rights.
- `open` turns a handle into a read-only one with
  `dir.attenuate!(Rights.readOnly)` (`store.d:656-666`).
- `requireWrite` stops a read-only `Store` from compiling any write path
  (`store.d:505-511`).

**The proposed rights can be capabilities:**

| Right       | Handle it needs                                                                                                                      | Capsicum analogue                                                                  |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| **Read**    | `results/` (lookup, open, read, fstat)                                                                                               | `CAP_LOOKUP, CAP_READ, CAP_FSTAT`                                                  |
| **Hold**    | one _append-only_ fd on its own journal, plus read on `leases/` to see marks                                                         | `CAP_WRITE` with no `CAP_SEEK`, on one fd; `CAP_FLOCK` for the flock variant below |
| **Publish** | `staging/` (create), `results/` (rename into it, never over an entry)                                                                | `CAP_CREATE, CAP_RENAMEAT_TARGET`                                                  |
| **Collect** | `leases/` (create and delete marks), `holders/` and `ended/` (read and rename), `results/` to `trash/` (rename), `trash/` (unlinkat) | `CAP_UNLINKAT, CAP_RENAMEAT_SOURCE`                                                |

**Hold should not need a writable store.**

- `flock(2)`: "A shared or exclusive lock can be placed on a file regardless of
  the mode in which the file was opened" **[fetched]**.
- The lock belongs to the open file description, and is released "when all such
  file descriptors have been closed" **[fetched]**. So the kernel releases it
  when the process dies. No pid checks are needed.
- **A shared `flock` on `results/<key>/record`, opened read-only, is a lease that
  needs only read permission.**
- The evictor would, after making its mark, try
  `flock(LOCK_EX|LOCK_NB)` on the record and skip the entry if that fails.
- The reader would: `flock(LOCK_SH)` → check for the mark → check that the
  locked inode is still the one at `results/<key>`. That is hazard pointers'
  announce-then-validate, with the kernel's lock as the fence.
- **Costs:**
  - one open fd per held key, which hits `RLIMIT_NOFILE` for runs that hold
    thousands of keys;
  - no record of recency;
  - on NFS, flock is emulated as `fcntl` locks, and "in order to place an
    exclusive lock, the file must be opened for writing" **[fetched]**. The
    evictor's side therefore needs write access to the record there.
- **Verdict:** right for the _read-only_ path (`ci cache explain`, other users,
  additional read-only stores). Wrong as a replacement for journals.

---

## Lessons for sparkles

**L1. Holder identity is weaker than the brief states. Fix it before anything
else.**

- `leaseHolder()` builds `<pid>-<Clock.currStdTime>c<n>n<pidns-inode>`
  (`libs/build-graph/src/sparkles/build_graph/execute.d:616-628`).
- `holderRuns` checks only `kill(pid, 0)` and the namespace inode
  (`execute.d:651-681`).
- **The "start time" is the store's open time on the wall clock, and nothing
  checks it.** Two consequences:
  1. **A reused pid keeps a dead holder "alive".** That is the safe direction,
     but it leaks leases and marks until the new process exits. To fix it,
     compare `/proc/<pid>/stat` field 22 (process start time) with a value
     recorded in the name.
  2. **No host or boot id.**
     - The initial PID namespace has the same inode on every Linux host
       (`PROC_PID_INIT_INO`) **[memory]**.
     - So two machines sharing `~/.cache` over NFS would judge each other's
       _live_ holders dead, and evict leased entries. **That is the unsafe
       direction.**
     - Git puts the hostname in `gc.pid` for exactly this reason (A5).
     - Add `/proc/sys/kernel/random/boot_id` (or the hostname), and treat any
       holder from another host or boot as running.

**L2. Close the read-only gap with RCU plus `Weak`, not with time alone.**

For `ci cache explain` and any reader that has no write access:

- open `results/<key>` as a directory handle;
- `openat` every file relative to it;
- at the end, check that `fstat(handle)` still matches `statat(results/<key>)`;
- treat `ENOENT` or a mismatch as a miss.

This makes eviction cost only a miss, **never wrong bytes**. When the reader
does need the entry to stay, add the `flock(LOCK_SH)` hold from B6.

Today `lease()` simply returns `true` for a read-only store (`store.d:1528-1529`).
That claims a protection it does not give. It should be its own,
honestly named path.

**L3. Keep hazard-pointer leases for writers. Do not adopt Git's grace
period.**

- Git admits its scheme "fall[s] short of a complete solution" (`git-gc.adoc:171-174`).
- Its two real races (check-then-unlink, and resurrection after the walk) are
  exactly what our lease-then-mark handshake rules out.
- A grace period is acceptable only as a _secondary_ floor, for example "never
  evict a result published in the last N minutes". That helps holders that
  cannot write.

**L4. The handshake is correct on one local file system, provided two rules
stay true. Write them into the spec.**

- **(a)** Every check re-opens its directory (`opendir`) _after_ its own write,
  because POSIX leaves `readdir` unspecified for entries added after `opendir`.
- **(b)** Every check reads the journal _after_ the mark exists.
- On NFS, both sides can miss each other (3 s / 30 s attribute and dentry
  caches; no coherence between clients).
- So: detect NFS with `statfs` (`f_type == NFS_SUPER_MAGIC`), and either
  - refuse to share across hosts (one store per host: put the boot id or
    hostname in the path), or
  - protect the mark/lease handshake with `fcntl` locks, which force the client
    to revalidate its caches.
- BGS1 already says "per user and machine". The code does not enforce it when
  `$XDG_CACHE_HOME` sits on a shared home directory.

**L5. "Holding is not using" is right. Git's cruft-pack history is the
evidence.**

- Git learned that one mtime for a whole pack means freshening one object
  keeps every object alive, which is why per-object `.mtimes` exist (A6).
- **Our recency has the same flaw.** BGS5 dates a result by "the latest
  modification time of a journal … that lists it", and every append re-dates
  the whole journal.
- So a key leased once at minute 1 of a 3-hour run counts as used at minute 180.
  This is the same "objects never leave the window" effect.
- If the separation is adopted:
  - record a use timestamp _per key_ (for example, timestamped journal lines, or
    fold per-key times into `recency.log`);
  - let a pure Hold, like Git's `.keep`, protect without dating anything.

**L6. Pin before publishing, and clean up pins automatically.**

- Git's `.keep`-before-the-index-is-renamed matches our "lease before the
  publishing rename" (BGS4). Keep it.
- Git never reclaims a crashed fetch's `.keep`. Our gc moving dead holders'
  journals to `ended/` is strictly better.
- Do not copy Git's 12-hour TTL. Death detection is precise once L1 is fixed.

**L7. Rights as capabilities.**

- Read / Hold / Publish / Collect map one-to-one onto attenuated directory
  handles (B6). The existing `attenuate!(Rights.readOnly)` is the seam to
  extend.
- Make Hold an **append-only fd to one's own journal**, or a **read-only fd with
  a shared flock**, never a writable store.
- Make Collect the only right that can create marks or rename out of
  `results/`.
- Keep revocation (BGS6 moving a corrupt entry while it is leased) safe the way
  L2 does: by having readers treat vanished files as misses.
