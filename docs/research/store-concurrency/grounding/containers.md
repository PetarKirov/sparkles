# Container image stores: concurrent reads, writes and garbage collection

## Changelog

- 2026-12-04, corrected after review 1 (finding 19): Q4 said that on a
  read-only file system containers/storage uses an additional image store
  without its lock. On `EROFS` the loop executes `continue` before appending
  the store, so it skips the store entirely; a read-only mount here also does
  not prove no other mount is writable.

How containerd, containers/storage (Podman, Buildah, CRI-O), the OCI registry
(distribution/distribution) and moby keep readers safe from deletion, and what
the sparkles build store should take from them.

## Sources

All code was read at these commits. Clones are shallow, under `/home/zlx/code/repos/go/`.

| Repo                      | Commit                                     | Note                                        |
| ------------------------- | ------------------------------------------ | ------------------------------------------- |
| containerd/containerd     | `ad49daafe188db482fccba4d62dd043f9e93f3af` | main, 2026-12-04                            |
| containers/container-libs | `3679c607fdb12065658fc5258040528299edc5e3` | `storage/` is containers/storage's new home |
| containers/storage        | `83cf57466529353aced8f1803f2302698e0b5cb7` | archived in 2025-08; README says "moved"    |
| distribution/distribution | `d4e4039de91cfec522e87fe218d8cab3cb28ee2c` | main, 2026-12-04                            |
| moby/moby                 | `a737a843be773c8d5035b5a1a16f0af5a8f49b4d` | main                                        |

Unless a path starts with another repo, containers/storage paths are relative
to `container-libs/storage/`. Anything marked **(memory)** comes from my
background knowledge and was not checked against code. `gh search issues`
returned almost nothing for containerd and containers/storage, so the race
survey there rests on code and tests, not on issue reports.

---

## 1. containerd

### Architecture in one paragraph

One daemon owns everything. Blobs live on disk in a content store
(`plugins/content/local`), addressed by digest. All metadata lives in one
bbolt database (`core/metadata`): which blobs exist per namespace, their
labels, images, snapshots, containers, **leases** and in-progress **ingests**.
Clients never touch the files directly; they call the daemon over gRPC. GC is
reachability: anything not reachable from a root is deleted.

### Q1. Layout and addressing

- Blobs are content-addressed: `blobs/<alg>/<hex>`. Uploads in progress live in
  `ingest/<hash of ref>/data` and are named by a client-chosen **ref** string,
  not by content.
- A committed blob is immutable. Labels (metadata) on it can change, but they
  live in bbolt, not in the file.

### Q2. Publication

- `plugins/content/local/writer.go:79-171` (`Commit`): fsync the ingest file,
  check size and digest, `Stat` the target, `os.Rename(ingest, target)`, then
  fsync the directory (`syncDir`). If the target already exists, it deletes
  its own ingest and returns `ErrAlreadyExists` (lines 148-154). That is the
  "first rename wins, the loser adopts" rule. The Stat-then-Rename gap is
  harmless because both files hold the same bytes.
- The metadata commit (`core/metadata/content.go:582-646`) runs in **one bbolt
  write transaction**: create the blob record, delete the ingest record,
  remove the ingest from the lease, add the blob to the lease. Visibility is
  that transaction. The file rename alone does not make a blob visible to a
  namespace; the bbolt record does.
- Only one writer per ingest ref at a time: `locks.go` keeps an in-memory map
  `ref -> since`; a second writer gets `ErrUnavailable` ("ref X locked for
  N"). That works only because one daemon owns the store.

### Q3. Reader protection

There are two different protections, and only one of them is a lease.

1. **Readers do not take leases.** `ReaderAt` (`core/metadata/content.go:766-787`)
   checks in a read transaction that the blob record exists, then opens the
   file (`plugins/content/local/store.go:147-159`). Once the file is open, Unix
   keeps the bytes alive even after `unlink`. Between the check and the open
   there is a small window where GC can delete it; the reader then gets
   "not found". Nothing closes that window. containerd accepts it: a reader
   that loses gets an error, never wrong bytes.
2. **Leases protect things a client will need _later_.** From
   `docs/garbage-collection.md:14-19`: leases tell the daemon "a resource may be
   used in the future after the client completes an operation, even though it
   currently is not seen as utilized". A lease is a bbolt bucket under
   `v1/<ns>/leases/<id>/` with sub-buckets for the content, snapshots, ingests
   and images it holds. Every write API takes the lease id from the request's
   context (gRPC header `containerd-lease`) and adds what it creates to it.

The key move: **check and hold in one transaction.** When a writer is opened
for a digest that already exists, the existence check and the lease insert
happen in the same bbolt write transaction (`content.go:398-410`, "Add content
to lease to prevent other reference removals from effecting this object").
Since GC holds a lock that stops all write transactions (Q7), GC either runs
fully before that transaction (the blob is gone, the writer re-uploads) or
fully after it (the lease is a root). There is no interleaving to reason about.

### Q4. Read rights vs keep-alive rights

- No file-level split: clients have no direct file access. Access control is
  per namespace and per gRPC socket. Anyone who can reach the socket can create
  leases, so "hold" is the same right as "write".
- Leases can be **flat** (`containerd.io/gc.flat`, `core/metadata/gc.go:97-101,
583-585`): hold only the named objects, not everything they reference. That
  is a cheap "hold just this" for a client that wants one blob.

### Q5. Liveness of holders

- **No process tracking at all.** The daemon cannot know if a client died.
  Instead, leases **expire**: label `containerd.io/gc.expire` (RFC 3339).
  `client.WithLease` (`client/lease.go:27-41`) creates a lease with a 24-hour
  expiry and returns a `done` func that deletes it; the docs say the expiry is
  there "in case the process dies before defer" (`docs/garbage-collection.md:37-39`).
- Ingests not under a lease get a 24-hour `expireAt` (`content.go:451-461`);
  an expired ingest stops being a root (`gc.go:700-722`).
- Expiry is checked only when GC runs (`gc.go:566-580`: an expired lease is
  simply skipped as a root, and then swept as unreachable). Expiry by itself
  does not schedule a GC; deleting a lease does (`leases.go:105-127`,
  `dirty.Add(1)`). So an expired lease's data stays until something else
  triggers a GC.

### Q6. Recency and eviction

- **No LRU and no size bound.** containerd deletes only what is unreachable.
  Size-based eviction is someone else's job: the kubelet's image GC deletes
  whole images by last-used time and disk thresholds **(memory)**.
- There is one recency mechanism, and it is opt-in: a **conditional
  reference** `containerd.io/gc.cond.snapshot.<snapshotter>=usedat<2h|<key>`
  on content or an image keeps a snapshot alive only while that snapshot's
  label `containerd.io/gc.cond.value-usedat` holds a time newer than 2 hours
  (`gc.go:103-118, 314-398`; test at `gc_test.go:337-345`). The "used at" time
  is a label a client writes explicitly. Nothing in containerd itself writes
  it (grep finds it only in `gc.go` and `gc_test.go`). So **reading does not
  count as use**; only an explicit "I used it" write does.

### Q7. GC algorithm and concurrency

`core/metadata/db.go:89-93, 272-286, 383-488`.

- A process-wide `sync.RWMutex` called `wlock`. **Every write transaction
  takes it shared** (`Update`, line 273). **GC takes it exclusive** (line 384).
  Read transactions do not take it at all: bbolt gives them a snapshot.
- While holding `wlock` exclusively, GC: scans roots (leases that have not
  expired, images, containers, objects labelled `gc.root`, ingests that have
  not expired) in a read transaction; runs a tricolor mark
  (`pkg/gc/gc.go`, `gc.Tricolor`); then in one write transaction deletes every
  unmarked record. So **no root can be added during mark-and-sweep**: every
  path that adds one is a write transaction, and those wait.
- Deleting the files happens in a second phase. `cleanupContent`
  (`content.go:875-…`) takes the content store's own lock `cs.l` exclusively,
  **re-reads** which blobs and ingests the metadata still names, then walks the
  disk and deletes every file that is not named. Every writer holds `cs.l`
  shared (`Writer` line 390, `Commit` line 601), so a blob being written cannot
  be deleted mid-write. And because the file sweep reads the metadata again
  _under_ that lock, a blob re-published between the two phases survives.
- Scheduling (`plugins/gc/scheduler.go:87-100, 237-290`): GC aims to hold the
  lock at most 2% of the time (`pause_threshold = 0.02`); it runs after any
  deletion, after 100 mutations, or on request (`SynchronousDelete`).
- The fsync of a large blob is done _before_ taking the bbolt lock
  (`content.go:608-618`), and finalization (fs-verity) after it, so a pending
  GC does not stall writes behind a slow disk.

### Q8. Corruption and crash recovery

- Half-written blobs live only under `ingest/`; a crash leaves the ingest,
  which GC removes once it is no longer a root (lease gone or 24 h passed).
- Commit checks size and digest before the rename (`writer.go:111-136`).
- A blob that is renamed into place but whose bbolt commit failed is just an
  unnamed file; the next file sweep deletes it.
- The comment at `content.go:628-630` ("Finalizing on every successful commit
  also repairs a blob published by a commit that rolled back") shows they hit
  exactly that case.

### Q9. Known races

- The read window in Q3 (check, then open) is real and unguarded. It is safe
  only because the result is "not found", not wrong data.
- `local/store.go:161-164` says it plainly: "While this is safe to do
  concurrently, safe exist-removal logic must hold some global lock on the
  store." The local store is safe only behind the metadata layer's locks.
- Shared namespaces: content shared across namespaces is protected for an
  in-progress ingest by recording the expected digest in the ingest record
  (`content.go:920-925`, "expected here may be from a different namespace so
  must be explicitly retained").

### Q10. What to take

- **Leases as named, expiring sets of keys** match sparkles' journals closely.
  containerd adds an expiry, so a dead client cannot pin data forever without
  any liveness check. Sparkles uses pid + start time + namespace instead, and
  that is stronger; but an expiry is a useful backstop for holders in another
  PID namespace, which sparkles today treats as alive forever.
- **Check-and-hold atomically** is the core rule. containerd gets it from one
  transaction under a lock that GC excludes. Sparkles gets the same guarantee
  without a lock from "append lease, then check mark, then check exists"
  versus "mark, then read journals". These are the same idea; keep them.
- **Separate "reading now" from "need later".** containerd does not lease
  plain reads: an open file descriptor protects bytes once opened, and losing
  the race is a clean "not found". That points to a fix for sparkles'
  read-only gap (see the last section).

---

## 2. containers/storage (Podman, Buildah, CRI-O)

### Architecture in one paragraph

No daemon. Many processes (each `podman` command, CRI-O, Buildah) open the same
store directly, so it is the closest match to sparkles' "no daemon, many
processes" model. Three stores (layers, images, containers) each keep a JSON
file and a **lock file** next to it. Processes coordinate with **POSIX
`fcntl` record locks**: shared for reading, exclusive for writing. Mounts are
reference-counted in a JSON file under the run directory (tmpfs).

### Q1. Layout and addressing

- Layers are addressed by a random or chain ID, not by content; they also carry
  compressed, uncompressed and TOC digests to find duplicates
  (`layers.go:990-1004`).
- A layer's files are immutable once complete, except that a container's
  top layer is writable. Metadata (names, flags, big-data) changes in place
  under the write lock.

### Q2. Publication

- A new layer is added to `layers.json` with the flag `incomplete = true`
  _before_ its contents are written (`layers.go:1631`), saved, then the diff is
  applied, then the flag is removed and saved again (`layers.go:1769-1773`).
  This is write-ahead intent, not an atomic rename.
- Duplicate producers: callers look up by digest under the lock and reuse an
  existing layer **(memory: c/image's storage destination does this per
  layer)**. Two pulls of the same image serialize on the layer store's
  exclusive lock for each metadata change, and on per-digest lock files under
  `<runroot>/<driver>-locks` (`store.go:1110-1113`, `digestLockRoot`) **(the use
  of those locks by c/image is from memory)**.

### Q3. Reader protection

- **Locks, held for the length of one operation.** `startReading` takes the
  file lock shared plus an in-process `RWMutex`; `startWriting` takes both
  exclusive (`layers.go:560-700`). Any deletion needs the exclusive lock, so it
  waits for current readers. But the shared lock is held for **one API call**,
  not for the life of a container or a build. Between calls nothing protects
  a layer.
- **Refusal instead of roots.** `DeleteLayer` (`store.go:2720-2775`) refuses to
  delete a layer that has children, is the top layer of an image, or belongs to
  a container. Higher layers (Podman) refuse to remove an image that a
  container uses. There is no "this process will need it soon" hold; a pull in
  progress is protected only because each step re-checks under the lock.
- **Mount counts** are the long-lived hold: `Mount` increments
  `MountCount` and saves `mountpoints.json` under `mountpoints.lock`;
  `Unmount` decrements. The field's own comment warns it is "a snapshot in
  time" and "should not be used for any decisions" outside the mount lock
  (`layers.go:100-119`).
- **Cache invalidation without re-reading.** Each lock file holds a 64-byte
  "last writer" token: time + counter + pid + random bytes
  (`pkg/lockfile/lastwrite.go:28-60`). A writer records a new token
  (`RecordWrite`); a reader compares its saved token with the file's and
  reloads the JSON only if it changed (`ModifiedSince`, `lockfile.go:209-244`).
  That is a cheap "has anything changed since I last looked?", the same job as
  sparkles' journal generation-and-length check.

### Q4. Read rights vs keep-alive rights: additional image stores

This is the closest prior art to sparkles' read-only store.

- An **additional image store** (AIS) is another store directory, "usually …
  read/only and stored on remote network shares"
  (`docs/containers-storage.conf.5.md:78-79`). Its layers and images are
  opened with `GetROLockFile` (`layers.go:1358-1360`, `images.go:623-626`).
- A read-only lock opens the lock file `O_RDONLY`
  (`internal/rawfilelock/rawfilelock.go:21-27`) and takes an `F_RDLCK`
  (`rawfilelock_unix.go:19-41`). POSIX lets you place a **read lock** with
  only read access to the file. So **a user who cannot write the store can
  still block writers** while they read: a real "Hold" right for
  read-only users, enforced by the kernel. This works only if the lock file
  already exists (the open uses `O_CREATE`, which fails without write access to
  the directory).
- If opening the image store fails with `EROFS` (its lock file cannot be
  created because the file system is read-only), the loop logs "Ignoring
  creation of lockfiles on read-only file systems" and executes `continue`
  **before** appending to `s.roImageStores` (`store.go:1098-1108`). So it
  skips that additional image store altogether: it is not used, rather than
  used without a lock. Read-only for this process's mount also does not show
  that no other mount of the same directory is writable, so this branch
  establishes no read-only Hold.
- A read-only store does **no repair**. Incomplete layers there are ignored
  rather than deleted (`layers.go:1010-1016`: "Incomplete layers in a
  read-only store are not treated as a reason to refuse to use other layers"),
  and stale temp directories are recovered only when the store is
  read-write (`layers.go:926-935`).
- Like the main store, the shared lock lasts one operation. A container
  running on an AIS layer has **no hold on it**; the admin who manages the AIS
  must not delete images that others use. That is a policy, not a mechanism
  **(memory: this is how it is documented and used for shared NFS stores)**.

### Q5. Liveness of holders

- **File locks die with the process.** The kernel releases `fcntl` locks when
  the process exits, so a crashed reader or writer never leaves a stale lock.
  (Note: `fcntl` locks are per-process, not per-fd, and closing _any_ fd on
  the file drops them. That is why the library keeps one fd per path per
  process in a global map, `lockfile.go:85-88`.)
- **Temp directories use a lock as a liveness flag.** `internal/tempdir/tempdir.go:15-60`
  documents the scheme: each temp dir `temp-dir-XYZ` has a sibling `lock-XYZ`
  held exclusively by its owner for as long as it lives. Recovery
  (`RecoverStaleDirs`, line 151) tries a non-blocking lock on each; if it
  gets the lock, the owner is dead and the directory is removed. No pid, no
  start time, no namespace question: the kernel answers "is the owner alive?".
- **Mount counts do not die with the process.** They are a persisted
  counter, so a crash leaks a count. The cure is the location: `runroot` is on
  tmpfs (`/run/containers/storage`, `docs/containers-storage.conf.5.md:59-71`),
  so a reboot clears all counts. `Unmount(force)` and `Shutdown(force)` reset
  them by hand.

### Q6. Recency and eviction

- None in the library. No size bound, no LRU. Pruning is a user action
  (`podman image prune`, `podman system prune`) that deletes whole images by
  "dangling" or by age filters **(memory)**.
- `store.GarbageCollect` (`store.go:4089-4110`, `layers.go:833-…`) only
  removes leftovers the metadata no longer names: driver layers without a
  record, orphan tar-split files and data directories.

### Q7. GC algorithm and concurrency

- Not a tracing GC. Deletion is explicit (per image or layer) and refuses
  anything still referenced (Q3). `GarbageCollect` runs under the exclusive
  lock of each store in turn.
- Lock order is fixed to avoid deadlock (`store.go:783-791`): graph lock,
  then layer store, then read-only layer stores, then image store, then
  read-only image stores, then container store.
- **Deletion is two-step, like sparkles' trash.** `internalDelete`
  (`layers.go:2122-2165`): set `incomplete` on the layer and save, so a crash
  mid-delete finishes the delete on the next load; then **move** the layer's
  files into a locked temp directory (`StageDeletion`); then remove the record;
  then, outside the store lock, remove the temp directory
  (`CleanupTemporaryDirectories`). The slow `rm -rf` does not hold the store
  lock.

### Q8. Corruption and crash recovery

- The `incomplete` flag is the recovery log. On every load of a read-write
  store, any layer still flagged incomplete is deleted, which needs the write
  lock: a reader that finds one upgrades to the exclusive lock and retries,
  up to a bound (`layers.go:598-685`, `1056-1098`).
- Stale temp directories are found by the lock trick (Q5) and removed.
- There is also `store.Check` / `Repair` (`check.go`) that verifies layer
  contents against recorded digests **(not read in detail)**.

### Q9. Known races

- The field comments are candid. `MountCount` "can change between subsequent
  calls" (`layers.go:100-119`). `store.go:835-837` has "FIXME: This field is
  only set when holding graphLock, but locking rules of the driver interface
  itself are not documented here. It is extensively used without holding
  graphLock." `store.go:839-843` has "FIXME: The following fields need
  locking, and don't have it."
- `startReadingWithReload` notes that against "non-cooperating writers" it
  ensures only that in-memory data is "not clearly out-of-date", and "we can't
  protect against those out-of-process writers modifying _files_ while we are
  assuming they are in a consistent state" (`layers.go:671-676`).
- The AIS model has no keep-alive, so deleting from an AIS under a running
  container is unsafe by design. I found no issue reports for it
  (`gh search` returned nothing useful).

### Q10. What to take

- **Kernel-released locks as liveness.** The tempdir lock trick beats
  pid + start time: it needs no `/proc`, works across PID namespaces (the
  kernel knows whether the lock holder is alive, whatever namespace it is
  in), and cannot be fooled by pid reuse. One caveat: POSIX locks on NFS
  depend on the lock daemon. For sparkles: each holder journal could carry
  an exclusive `flock`/OFD lock held for the process's life. A remover that
  can take the lock knows the holder is dead, **including holders in other
  PID namespaces**, which sparkles today must treat as alive.
- **A shared lock taken with read-only access** is a real "Hold" right for
  users who cannot write. It suits a read-only sparkles opener: it could
  hold a shared lock on a store-wide file while it reads, and eviction would
  take that lock exclusive just around its "rename to trash" step. That
  blocks eviction only for the length of one read, not a whole run.
- **"Last writer" tokens** to skip re-reading unchanged metadata: sparkles
  already does this with journal generation and length.
- **Avoid** the persisted mount count: a counter that a crash leaks needs a
  tmpfs or a manual reset to recover. Sparkles' append-only journals per
  holder are better, because a dead holder's whole journal can be discarded
  at once.

---

## 3. OCI distribution (the registry)

### Architecture in one paragraph

A registry stores blobs by digest in a backend (filesystem, S3, GCS…) at
`/docker/registry/v2/blobs/<alg>/<xx>/<hex>/data`. Each repository has
**link files** (`_layers/<alg>/<hex>/link`, `_manifests/revisions/…/link`,
`_manifests/tags/<tag>/current/link`) that point at global blobs. The registry
process serves HTTP; GC is a separate offline command.

### Q1. Layout and addressing

- Blobs: content-addressed and immutable. Links: small files naming a digest;
  they are the references.
- Uploads in progress: `_uploads/<uuid>/` with a `startedat` file.

### Q2. Publication

`registry/storage/blobwriter.go:327-378` (`moveBlob`): after the upload is
verified, `Stat` the global blob path. **If it exists, assume it is the same
content and return** (lines 343-348: "If the path exists, we can assume that
the content has already been uploaded"). Otherwise `driver.Move` the upload
into place. Then the repository's link is written **(memory: in
`linkBlob`)**. A blob is visible in a repository once its link exists; the
manifest push then checks that every referenced blob is linked.

### Q3. Reader protection

**Nothing**, while GC runs. The documented rule is stop-the-world:

> You should ensure that the registry is in read-only mode or not running at
> all. If you were to upload an image while garbage collection is running,
> there is the risk that the image's layers are mistakenly deleted leading to
> a corrupted image. (`docs/content/about/garbage-collection.md:83-87`)

`maintenance.readonly.enabled` (`docs/content/about/configuration.md:545-553`)
rejects writes and is meant to be set, with a **restart**, before GC and
cleared, with another restart, after. Reads are still served during GC; a
read of a blob GC deletes fails (it is unreferenced, so only a client holding
a stale reference would read it).

### Q4. Read rights vs keep-alive rights

Pull access versus push access is enforced by token auth per repository. A
puller can never keep anything alive; only a manifest (a push) is a root.

### Q5. Liveness of holders

No holders exist. Unfinished uploads are purged by age: `uploadpurging`
(`age: 168h`, `interval: 24h`, `configuration.md:179-183`;
`registry/storage/purgeuploads.go:33-45`). Uploads without a `startedat` file
are treated as "far in the future", so they are never purged (line 25).

### Q6. Recency and eviction

None. A registry keeps everything that a tag or manifest reaches. (Pull-through
caches have a separate TTL scheduler **(memory)**.)

### Q7. GC algorithm and concurrency

`registry/storage/garbagecollect.go:35-226`, `MarkAndSweep`:

1. **Mark:** for every repository, list every manifest and mark it and
   everything it references (`markManifestReferences`). With
   `--delete-untagged`, an untagged manifest is not marked and is queued for
   deletion.
2. **Sweep:** delete queued manifests; list **all** blobs and delete those not
   marked; then delete each repository's layer links that point at unmarked
   blobs.

It has no locks, no leases and no grace period. It is safe only if nothing
writes during the run.

### Q8. Corruption and crash recovery

- Uploads are verified by digest before the move.
- `moveBlob` trusts an existing blob without verifying it ("While it may be
  corrupted, detection of such corruption belongs elsewhere").
- GC crashing midway leaves some unmarked blobs undeleted; the next run
  finishes the job. Sweeping deletes only unmarked blobs, so a crash cannot
  delete marked ones.

### Q9. Known races (code and issue tracker)

- **Push during GC (documented).** A client uploads blobs, then pushes the
  manifest. Between those two steps the blobs are unreferenced. If GC's mark
  ran before the manifest landed, its sweep deletes them, and the manifest
  then refers to missing blobs. This is why read-only mode exists.
- **Stat-then-skip in `moveBlob`.** If GC deletes a blob between another
  upload's `Stat` (which saw it) and that upload's link write, the new upload
  is thrown away and the link points at nothing. The same kind of
  check-then-act gap that sparkles closes with "append lease, then check the
  mark".
- **Issue #2881** (open, 2019): "Garbage collect cleans unfinished uploads".
  They ran GC every 10 minutes; large images that took longer to push could
  not be pulled afterwards. This is the push-during-GC race seen in
  production.
- **Issue #3899** (open, 2023): "garbage collection corrupts registry".
  Images went missing after a monthly GC, and re-pushing did not help until
  the registry was **restarted**, because the registry's blob-descriptor cache
  still said the deleted blobs existed, so pushes skipped uploading them.
  Lesson: **a cached "it exists" must not outlive a GC.** (The issue's root
  cause is not confirmed in the thread excerpt I read.)
- **Issue #4939** (open, 2026-08): `--delete-untagged` occasionally deletes
  blobs that live tagged manifests still reference. No reproduction, cause
  unknown. I did not trace it.

### Q10. What to take

- **Do not copy** the stop-the-world model. It is what you get without a hold
  protocol, and its race shows up in the issue tracker.
- **Copy the age-based purge of abandoned uploads**, as a backstop for any
  staging area. Sparkles already removes "stale `staging/` entries"; make sure
  "stale" means "owner provably dead" (lock or pid), not just "old", or a slow
  producer loses its work as in #2881.
- **Never trust an "exists" answer across eviction.** A sparkles plan or
  run-level cache (e.g. BGS12's whole-run record) that remembers "this key
  was present" must re-check with a lease before use. BGS12 should be checked
  for this.

---

## 4. moby (Docker) — short

- With the containerd image store (now the default for new installs
  **(memory)**), moby delegates content and snapshot GC to containerd and uses
  containerd leases.
- The legacy graph-driver store (`daemon/internal/layer/layer_store.go`) uses
  **in-memory reference counts** in the one daemon: `Get`/`Register` add one,
  `Release` subtracts one, and a layer is deleted when it reaches zero
  (lines 421-445). Counts are rebuilt from images and containers at startup,
  so a crash cannot leak one. That only works because there is a single
  process.
- Deletion renames the layer directory to `<chainid>-<random>-removing`
  first, then removes the driver data, then the directory (lines 392-418).
  Startup finds leftover `-removing` directories and finishes them
  (`filestore.go:314-317`). This is the same "rename to trash, then delete"
  as sparkles' `trash/`.

Nothing here that the other three do not cover better.

---

## Comparison table

|                                              | containerd                                     | containers/storage                      | distribution                             | sparkles (today)                              |
| -------------------------------------------- | ---------------------------------------------- | --------------------------------------- | ---------------------------------------- | --------------------------------------------- |
| Coordinator                                  | one daemon                                     | none (file locks)                       | one server; GC offline                   | none (files + renames)                        |
| Publish                                      | fsync, rename, then bbolt tx                   | `incomplete` flag, write, clear flag    | Stat, then move if absent                | staging, fsync, rename; first wins            |
| Reader held by                               | nothing (open fd); lease for "later"           | shared `fcntl` lock for one call        | nothing                                  | lease line in own journal                     |
| Keep-alive for a reader without write access | n/a (daemon decides)                           | shared lock through an `O_RDONLY` fd    | none                                     | none (the known gap)                          |
| Dead-holder detection                        | lease expiry (24 h default)                    | kernel drops the lock                   | upload age (168 h)                       | pid + start time + namespace                  |
| Recency                                      | none; opt-in `usedat` label                    | none                                    | none                                     | journal mtime; folded log                     |
| GC                                           | tricolor mark-sweep under exclusive write lock | explicit deletes, refused if referenced | offline mark-sweep, needs read-only mode | per-key mark, check journals, rename to trash |
| Roots added during GC                        | impossible (writes wait)                       | impossible (exclusive lock)             | **lost** (documented race)               | lease-vs-mark handshake                       |
| Crash mid-delete                             | unnamed files swept later                      | `incomplete` flag finishes it           | next GC finishes it                      | trash/ + dead-mark reclaim                    |

---

## Lessons for sparkles

1. **Keep the lease-vs-mark handshake.** It gives what containerd gets from
   "existence check and lease insert in one transaction, while GC excludes
   all write transactions", without a daemon or global lock. The registry is
   what happens without it: a gap between "blob uploaded" and "blob
   referenced" that GC can fall into (#2881), and a check-then-skip in
   `moveBlob`.

2. **Close the read-only gap with a short shared lock, not a journal.** For
   an opener that cannot write (`ci cache explain`), do what containers/storage
   does for additional image stores:
   - Keep one store-wide lock file, created by any writer. A read-only opener
     opens it `O_RDONLY` and takes a **shared** OFD or `flock` lock, which the
     kernel allows with read access only.
   - Hold it for the duration of one read of one entry (open the entry's
     files, or read them through), then drop it.
   - Eviction takes the lock **exclusive** only around step 4 (rename to
     `trash/`), never while reading journals. Writers' leases still use
     journals; only readers that cannot write use the lock.

   This is the "Read" right of the proposal, made safe. It cannot keep
   anything alive across a run; it only makes one read atomic with respect to
   eviction, which is all a read-only tool needs. Even simpler, following
   containerd: **open every file of the entry first, then re-check that no
   mark exists and the entry is still in `results/`**. If both hold, the open
   descriptors keep the bytes alive on Unix even if the entry moves to
   `trash/` and is deleted. If not, treat it as a miss. This needs no lock at
   all. It does need the reader to keep descriptors, not paths, and it
   breaks if `trash/` removal ever truncates or rewrites files instead of
   unlinking them. Check that.

3. **Use a kernel lock as the liveness test for holders.** Have each process
   hold an exclusive `flock`/OFD lock on its own `holders/<holder>` journal (or a
   sibling `holders/<holder>.lock`) for its whole life, as containers/storage
   does for temp dirs. A remover's non-blocking try-lock then answers "is it
   alive?" exactly, across PID namespaces and containers, with no pid-reuse
   risk. Keep pid + start time as a fallback for file systems without working
   locks (some network file systems), and as a cross-check.

4. **Add an expiry as a backstop, as containerd does.** A lease from a holder
   that the store cannot prove dead (another namespace today, a broken lock
   tomorrow) should still stop counting after a long bound, such as 24 h or a
   few days. Otherwise one stuck container can pin the store over its bound
   forever. containerd's experience is that a 24-hour default with explicit
   `done()` is enough for normal use.

5. **"Holding is not using" is what containerd does.** Its leases never update
   any recency. Its only recency signal (`usedat`) is a separate label a client
   writes on purpose. That supports the proposal: a Hold right appends to the
   journal without advancing LRU; a deliberate "used" record advances it.
   Note what it needs: if the journal's mtime is the recency (BGS5), then a
   hold-only append must not touch that file, or must go to a different file
   (for example `holders/<holder>.holds`), so mtime keeps meaning "used".

6. **Keep the right to collect separate and cheap to check.** All three
   systems keep deletion to one party: containerd's daemon GC; the
   containers/storage process that holds the exclusive lock; the offline
   `registry garbage-collect`. Sparkles lets any process evict, which is fine
   given the handshake, but the proposed Collect right should be something a
   read-only opener provably cannot exercise (it cannot rename into `trash/`
   anyway, since it has no write access).

7. **Invalidate caches of "exists" on eviction.** The registry's descriptor
   cache kept deleted blobs "present" until a restart (#3899). Any sparkles
   record that remembers a hit across runs (BGS12 whole-run records, kept
   plans) must re-lease and re-check each key, never trust the record alone.
   Check BGS12 for this.

8. **Do the slow work outside the critical section.** containerd fsyncs before
   taking its lock and finalizes after it; containers/storage moves a layer to
   a temp dir under the lock and deletes it outside. Sparkles already does the
   equivalent (rename to `trash/`, delete later). Keep `rm -rf` and hashing
   out of the mark-to-unmark window, so a mark blocks lookups for as short a
   time as possible.

9. **Purge abandoned staging only when the owner is provably dead.** The
   registry purges uploads by age alone and had to raise the default to a week
   (#2881 shows why). Use the lock (lesson 3) to decide; use age only as the
   last resort.
