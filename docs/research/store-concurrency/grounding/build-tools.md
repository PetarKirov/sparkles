# How build tools' local caches handle concurrent read, write and GC

## Changelog

- 2026-12-04, corrected after review 1 (finding 19): lesson 4 said Turborepo
  maps a vanished entry to a miss. Only its archive open does; a missing
  `-meta.json` propagates an error, even after the archive was restored.
- 2026-12-04, corrected after review 1 (finding 19): section 3.1 and summary
  item 4 presented Cargo's read-only shared lock as a hold. Cargo proceeds
  without a lock when the lock file cannot be opened, on NFS, and where
  `flock` is unsupported, so the hold is best effort, not guaranteed.

Systems studied: Bazel (disk cache, repo contents cache, install bases, output
base lock, remote lease extension), Buck2 (deferred materializer, v2 disk-state
materializer, `clean --stale`), Cargo (global cache tracker, package cache lock,
build-dir lock), ccache, sccache, Turborepo.

All facts below come from reading the code at these commits, unless marked
otherwise:

| Repo      | Commit                                     | Local clone                             |
| --------- | ------------------------------------------ | --------------------------------------- |
| bazel     | `e36c0dfdb4f1c69297cd1d0cc28d48a7e05dd8ee` | /home/zlx/code/repos/java/bazel         |
| buck2     | `9b15b7af32d43ccbe89c820175bfbffdd610e8c1` | /home/zlx/code/repos/rust/buck2         |
| cargo     | `e7155031f4a75f3ccf0f9bd529ad3074a7e0d0f3` | /home/zlx/code/repos/rust/cargo         |
| ccache    | `43bff5101ad4b292edfceae00345de952fbace04` | /home/zlx/code/repos/cpp/ccache (new)   |
| sccache   | `27ecce85e2f503c0f61dcc171b0af19dbc37b1c8` | /home/zlx/code/repos/rust/sccache (new) |
| turborepo | `4e3bdf1eff825764acff269b8e71760e5e5c9300` | /home/zlx/code/repos/rust/turborepo     |

Issue-tracker search was shallow (a few `gh search issues` queries). It found
nothing that changes the picture below. Treat "known bugs" sections as "what
the code and its comments admit", not as a full survey.

## Summary table

| System                    | Reader protection from GC                                                                                      | Recency source                               | Does a read count as use?                  | GC exclusion                                         |
| ------------------------- | -------------------------------------------------------------------------------------------------------------- | -------------------------------------------- | ------------------------------------------ | ---------------------------------------------------- |
| Bazel disk cache          | **None.** Race accepted; a miss or a retry covers it                                                           | file mtime, touched on every hit             | yes (touch on read)                        | `gc/lock` flock: only one GC at a time               |
| Bazel repo contents cache | **shared flock held for the whole command**; GC takes it exclusively, one hash dir at a time                   | mtime of `*.recorded_inputs`                 | yes                                        | same lock                                            |
| Bazel install bases       | shared flock per install base, held by client and server for life                                              | dir mtime, touched by the client on each run | yes                                        | exclusive `tryGet`, backs off if held                |
| Buck2                     | one daemon owns buck-out; in-process "active" flag / v2 path leases; clean stops when any command arrives      | sqlite `last_access_time`, buffered          | yes                                        | in-process gate, no file locks                       |
| Cargo                     | **shared flock** (`Shared` mode) for the whole build; GC needs `MutateExclusive`                               | sqlite last-use DB, 5-min resolution         | yes ("use" = the build needed the package) | exclusive flock; auto-GC uses try-lock and skips     |
| ccache                    | none for readers (read whole file, then touch mtime); content locks only serialise writers vs cleanup counters | file mtime, touched on hit                   | yes                                        | symlink lock files, broken after 2 s idle, heartbeat |
| sccache                   | in-process mutex inside one server; IPC clients get a path with no hold                                        | in-memory LRU, seeded from mtime at start    | yes (RW mode); in-memory only (RO mode)    | none between processes                               |
| Turborepo                 | none                                                                                                           | archive mtime = **write time only**          | **no** (FIFO in practice)                  | none; eviction thread starts at every run            |

The pattern: **only lock-based systems (Cargo, two Bazel caches) truly protect
readers, and they do it with kernel file locks.** Most CAS-style caches (Bazel
disk cache, ccache, sccache, Turborepo) protect nobody. They rely on (a)
recency touches, (b) POSIX "an open file survives unlink", and (c) treating
"vanished" as a cache miss.

---

## 1. Bazel

### 1.1 Disk cache (`--disk_cache`)

**Layout.** `<root>/[<digest-fn>/]ac/<xx>/<hash>` and `.../cas/<xx>/<hash>`,
plus `<root>/tmp/` and `<root>/gc/`
(`src/main/java/com/google/devtools/build/lib/remote/disk/DiskCacheClient.java:96-107, 391-399`).
The CAS is addressed by content hash. The AC is addressed by action key and
holds an `ActionResult` proto that refers to CAS blobs by digest.

**Publish.** Write to `tmp/<uuid>`, fsync, then `rename` onto the final path
(`DiskCacheClient.java:447-471`, fsync at 412-440). For the CAS, an existing
entry is only "refreshed" (mtime touched) and the write is skipped (452-454).
For the AC, rename overwrites, so the **last writer wins** (AC entries are not
immutable). On Windows a rename onto a file that is open fails; that is
tolerated if the target now exists
(`vfs/FileSystemUtils.java:539-556`).

**Reader protection: none, on purpose.** The class doc says so:

> "Although we could have arranged for an ongoing garbage collection to block a
> concurrent build, we judge it to not be worth the extra complexity; assuming
> that the collection policy is not overly aggressive, the likelihood of a race
> condition is fairly small, and an affected build is able to automatically
> recover by retrying." (`DiskCacheClient.java:61-68`)

What happens instead:

- A read first touches the mtime (`refresh`, 122-141), then copies. If the file
  is gone by the copy, `FileNotFoundException` becomes `CacheNotFoundException`,
  a plain miss (183-199).
- **AC-before-CAS touch order.** `downloadActionResult` touches the AC entry
  first, then every blob it refers to, so "the blobs are always newer than the
  action result, so that trimming the cache in LRU order cannot create dangling
  references" (315-318). The GC sorts by `(mtime, path)`, so on a tie an `ac/`
  path sorts before `cas/` (`DiskCacheGarbageCollector.java:70-78`).
- **Integrity check.** With `checkActionResultIntegrity`, an AC hit whose blobs
  are not all present is reported as a miss (324-332). It is on unless lost-input
  rewinding is on (`RemoteModule.java:699-700`). With rewinding, a blob that
  vanishes later is recovered by re-running the producing action.
  `--experimental_remote_cache_eviction_retries` (default 5) retries the whole
  build on such errors (`exec/ExecutionOptions.java:616-624`).
- `touch` uses `NOW_SENTINEL_TIME` (utimes with NULL), so it works on files
  owned by another user if the directory is shared (124-126).

**Read rights vs keep-alive.** A reader that cannot write cannot touch, so its
reads do not count as use. Nothing else keeps an entry alive.

**Holders' liveness.** Not needed: there are no holders.

**Recency / policy.** mtime = last store or retrieve. `--disk_cache_gc_max_size`
and/or `--disk_cache_gc_max_age`. GC runs as an idle task after
`--disk_cache_gc_idle_delay` (default 5m) of server idleness
(`options/RemoteOptions.java:504-549`, `DiskCacheGarbageCollectorIdleTask.java:59-106`).

**GC algorithm.** Scan the whole tree in parallel (skipping `tmp` and `gc`),
sort oldest first, delete until under size and age limits
(`DiskCacheGarbageCollector.java:85-100, 216-266`). Two guards:

1. `gc/lock` is taken with an exclusive **try**-lock, so only one GC runs at a
   time (184-190). It does not exclude readers or writers.
2. Before each delete, it re-stats the file and **skips it if the mtime changed
   since the scan** ("The entry was likely accessed by a build since we statted
   it", 294-298). This is an optimistic check. A touch between the re-stat and
   the `unlink` is still lost.

**Crash recovery.** Temp files go in `tmp/`. A rename is atomic, so half-written
entries never appear. Nothing verifies an entry's contents on read. (The remote
path has `--remote_verify_downloads`; I did not trace whether it applies to
disk.)

**Concurrent servers.** Any number of Bazel servers can share one disk cache.
Coordination is the filesystem only: rename for publish, mtime for recency,
`gc/lock` against duplicate GC.

### 1.2 Repo contents cache: the locked design

`bazel/repository/cache/LocalRepoContentsCache.java` is the one Bazel cache that
does protect readers:

- `gc_lock`: "While a shared lock is held, no garbage collection should happen.
  While an exclusive lock is held, no reads should happen." (61-66)
- Every command takes the **shared** lock in `beforeCommand` (blocking, with a
  profiler task "waiting to acquire repo cache lock") and drops it in
  `afterCommand` (`bazel/BazelRepositoryModule.java:408-418, 803-812`).
- GC (an idle task) takes the **exclusive** lock with `tryGet` **per
  first-level hash directory**: "Yield between input hashes so commands in
  other servers can acquire the shared lock without waiting for the entire
  cache scan. If the lock is busy, abort GC" (256-258). Small critical sections
  keep the writer from starving readers.
- Deleting means: remove the `.recorded_inputs` marker, then rename the content
  dir into `_trash/<uuid>`. `_trash` is emptied **outside** the lock: "No one
  is reading from these files" (225-236, 279-283). This is the same move-to-trash
  step sparkles uses.
- It also dedupes identical entries made when two servers fetched the same repo
  at once: "The servers that have their referenced entry deleted will roll over
  to the next entry on the next build." (272-275)

### 1.3 Install-base GC and the output-base lock

- `server/InstallBaseGarbageCollector.java:30-37, 99-137`: each install base has
  a sibling `<name>.lock`. Client and server hold it **shared**; the server never
  releases it explicitly. "It goes away when the server process dies."
  (`runtime/BlazeRuntime.java:1555-1570`). GC `tryGet`s it **exclusive**,
  re-checks the mtime under the lock, renames the dir to `<uuid>.deleted`,
  deletes the lock file, then deletes the tree. Leftover `*.deleted` dirs are
  finished by the next GC (90-95). The code admits a race with old binaries
  that don't lock (115-117).
- The client's output-base lock (`src/main/cpp/blaze_util_posix.cc:624-657,
695-776`) uses **OFD locks** (`F_OFD_SETLK`), falling back to POSIX `F_SETLK`,
  because "POSIX locks can be lost 'accidentally' due to any close() on the lock
  file". After locking it checks `st_nlink > 0` (`StillExists`) to detect a
  lock file that was deleted and replaced meanwhile. An exclusive holder writes
  `pid=…, cwd=…, tty=…` into the file **for humans only** ("not parsed
  otherwise"). Waiters print it and poll every 500 ms. One server per output
  base is enforced this way.
- `FileSystemLock.java:119-132` notes the classic POSIX trap: closing **any**
  fd on a file drops all of the process's POSIX locks on it.

### 1.4 Remote cache leases (`--experimental_remote_cache_lease_extension`)

- `--experimental_remote_cache_ttl` (default 3h): "The guaranteed minimal TTL of
  blobs in the remote cache after their digests are recently referenced e.g. by
  an ActionResult or FindMissingBlobs" (`options/CommonRemoteOptions.java:47-60`).
- With lease extension on, a background thread walks every action output that
  Skyframe knows is remote-only. It sends `FindMissingBlobs` per action ("We
  assume remote server will extend the leases for all referenced blobs by a
  FindMissingBlobs call"), then stores `now + ttl` as the new expiry in metadata
  and in the local action cache. It reschedules itself for when the earliest
  lease would expire (`remote/RemoteLeaseExtension.java:111-151, 178-217`).
- So the lease is **client-side bookkeeping on top of a server-side TTL**: an
  existence query doubles as a keep-alive. The client trusts its own expiry
  times and does not re-check before that time.

### 1.5 What Bazel gets right and wrong for us

- Right: rename publish; ordering touches so the referrer is older than its
  referents; GC re-stats before deleting; move-to-trash then delete outside the
  lock; per-shard exclusive try-locks so GC yields; OFD locks; `st_nlink` check.
- Accepted risk: the disk cache has no reader protection at all. Bazel can
  afford this because it re-runs actions on lost inputs. Our `ci` would need a
  similar "vanished → miss/rebuild" fallback to make that safe.

---

## 2. Buck2

### 2.1 Model

Buck2 sidesteps cross-process concurrency: **one daemon per (project, isolation
dir) owns `buck-out`**. Clients that need to start, stop or replace the daemon
take a `buckd.lifecycle` file lock first
(`app/buck2_client_ctx/src/daemon/client/connect.rs:1302-1307`). All
materializer state lives in that one process, and its sqlite DB is private to
it.

### 2.2 Deferred materializer (current default)

- **State.** An in-memory trie of artifacts, mirrored into sqlite (`path,
metadata, last_access_time, classification`;
  `buck2_execute_impl/src/sqlite/materializer_db.rs:33-45`). If the DB fails to
  load or its version doesn't match, it is **thrown away and recreated**
  (90-99). The DB is a cache of knowledge, not a source of truth.
- **Materialized entry** (`materializers/deferred/artifact_tree.rs:186-200`):
  `last_access_time` plus `active: bool`, "Artifact declared by running daemon.
  Should not be deleted without invalidating DICE nodes, which currently means
  killing the daemon."
- **Use = declare/match/ensure.** A matching declare sets `active = true` and
  `last_access_time = now`, and writes sqlite at once
  (`deferred/command_processor.rs:1170-1190, 1205-1227`). A re-use with nothing
  to materialize only buffers the path; the buffer is flushed periodically or
  when full (`AccessTimesUpdates::Full|Partial`, 1345-1360, 628-632). So **reads
  count as use**, with batched writes.
- **`clean --stale`** (`deferred/clean_stale.rs`): the default keep time is 7
  days (line 90). Only `Materialized { active: false, last_access_time <
keep_since }` is stale (1938-1956, 2050-2062). Untracked files under buck-out
  are deleted. Active artifacts survive, except under the adaptive low-disk
  mode, which may "unmaterialize" active intermediate outputs only if they can
  be fetched back (CAS copy whose TTL outlasts the next refresh, or after a
  confirmed upload; 2099-2260).
- **GC vs running commands: the cleaner always yields.** `BackgroundCleanupGate`
  (`materializers/deferred.rs:166-227`): cleaning starts only when no command
  holds a "prevention"; a command that arrives while cleaning runs drops the
  clean's liveness guard (`interrupt_clean`, 384-391) and waits for it to stop
  (`prevent_background_cleanup`, 528-533). **Every** command sent to the
  materializer also interrupts a clean (`send`, 394-401). Deletion stops between
  paths.
- **TTL refresh.** `TtlRefreshConfiguration` (`deferred.rs:307-324`) refreshes
  remote-CAS TTLs for artifacts not on local disk. It is the same idea as
  Bazel's lease extension, done by the daemon.

### 2.3 v2 "disk-state" materializer (in development)

`materializers/v2/{core,tree,clean_stale}.rs` replaces the `active` flag with
**path leases**. Read and write leases sit in a trie with FIFO wait queues,
owned by one processor thread that does no I/O (`v2/core.rs:11-42`,
`v2/tree.rs:11-29`). Notable rules:

- "A request's roots are queued in one processor step, so … the wait-for
  relation follows queue order and has no cycles" (core.rs:31-36). This is a
  written deadlock-freedom argument.
- Clean-stale "deletes under write holds the tree grants only if the path is
  still what the scan saw and nobody holds or awaits it. The cleaner never waits
  for a lease and never gets ahead of a request that does"
  (`v2/clean_stale.rs:16-19`). That is: GC takes a write lease with try-only
  semantics and re-validates.
- "Active" is redefined as "access time at or after the daemon's start"
  (clean_stale.rs:21-23).
- `strict_leases` (a test option) **deletes an intermediate root the moment its
  last lease is released, so a reader that outlives its lease fails where it
  would otherwise work by luck** (`deferred.rs:298-304`). This is a good test
  technique for us.

### 2.4 Read-only, liveness, crash

- No read-only mode: buck-out is the daemon's private territory.
- Holder liveness is the daemon itself. When it dies, all leases and active flags
  go with it, and the next daemon starts with everything inactive (from sqlite).
- A crash mid-materialization: the DB records only finished state. Anything on
  disk that is not tracked counts as "untracked" and is deleted by the next
  clean.

---

## 3. Cargo

### 3.1 Package cache lock (`src/util/cache_lock.rs`)

Three modes on two lock files, `.package-cache` ("download") and
`.package-cache-mutate` ("mutate") (doc 25-60, enum 98-140, names at 459-462):

| Mode                | Takes                             | Blocks / is blocked by                      |
| ------------------- | --------------------------------- | ------------------------------------------- |
| `DownloadExclusive` | download lock, exclusive          | other downloaders; `MutateExclusive`        |
| `Shared`            | mutate lock, **shared**           | `MutateExclusive` only (downloads go ahead) |
| `MutateExclusive`   | mutate excl., then download excl. | everything                                  |

- **The key point for us:** "a `DownloadExclusive` lock does _not_ interfere with
  a `Shared` lock. The download process generally does not modify source files
  (it only adds new ones)". **Adding new immutable entries runs concurrently
  with readers. Only deleting or changing entries needs to exclude them.**
- A fixed lock order (mutate, then download) prevents deadlock. Upgrading from
  shared to exclusive panics (269).
- A build holds `Shared` for the whole build phase. So a GC (`MutateExclusive`)
  can never delete a source a running build reads.
- **Read-only users can usually hold things alive, but not guaranteed.**
  `lock_shared_*` opens the lock
  file read-only (`open_ro_shared_create`) and takes a shared `flock`, which
  works on an `O_RDONLY` fd. If even that fails (e.g. the file can't be
  created), it carries on without a lock, so no hold: "locking is mostly a best-effort
  attempt. If cargo home is read-only, we don't want to fail" (217-235). An
  exclusive request on a read-only FS (EROFS/EACCES) falls back to a shared lock
  "to at least try to … coordinate" with a writable cargo (284-307, 542-552).
- Older cargos (<1.74) took no lock during builds. The doc accepts the race:
  "the only consequence is that one side or the other encounters an error and
  needs to retry" (66-82).
- On NFS, all flocks are skipped, because `flock` there can block forever even
  when non-blocking (`util/flock.rs:370-383`). A file system whose `flock`
  reports "unsupported" is treated the same way: `try_acquire` returns
  `Ok(true)`, i.e. "acquired", without a lock (`util/flock.rs:385-391`).

### 3.2 Global cache tracker (`src/workspace/global_cache_tracker.rs`)

- A sqlite DB (`$CARGO_HOME/.global-cache`) with one table per kind (registry
  index, `.crate`, extracted src, git db, git checkout) holding a last-use
  timestamp and size (doc 1-27).
- **What counts as use.** A use is recorded when cargo _needs_ the package in
  this command, even if nothing is downloaded. `unpack_package` finds an
  existing `.cargo-ok` and calls `mark_registry_src_used` before returning
  (`src/sources/registry/mod.rs:555-574`), and likewise after a fresh unpack
  (603-609). Index and git uses are recorded the same way. So **reading counts
  as use**, at command level, not file level.
- Uses are batched in memory (`DeferredGlobalLastUse`) and written in one
  transaction (`save`, 1579-1594). Timestamps are only rewritten if older than
  `UPDATE_RESOLUTION` = 5 min ("reduce the amount of disk I/O when running cargo
  multiple times within a short window", 144-148).
- **DB access needs the package cache lock**, not sqlite's own locking. Reasons:
  a visible "Blocking" message and no 5-second sqlite timeout (46-57). There is
  **no WAL**, because WAL needs shared memory and breaks on network mounts
  (64-72).
- **A read-only cache home:** saving fails, and `CannotOpen`/`ReadOnly` sqlite
  errors are silenced (`is_silent_error`, 1809-1820; `save_no_error`,
  1600-1621). So a read-only user's reads are not recorded as use, but their
  shared flock (if they got one) still blocks GC while they run.
- `sync_db_with_files` reconciles the DB with disk for files added by old
  cargos or removed by hand (doc 81-84, 99-102).

### 3.3 GC (`src/workspace/gc.rs`)

- Automatic: at most once per `cache.auto-clean-frequency` (default "1 day"),
  with the last run time stored in the DB. Defaults: extracted sources 1 month,
  downloaded `.crate` and index 3 months (33-38).
- `auto_gc` takes `MutateExclusive` with **try**-lock and silently skips if
  anyone holds any lock: "Automatic GC is intended to be opportunistic"
  (74-81; doc in tracker 59-62). It runs only after downloads, so this run's use
  data is saved first (44-49).
- **It is disabled when offline**: "If the user is indefinitely offline, we
  don't want to delete things they may later depend on" (52-58).
- Manual `cargo clean gc` blocks for `MutateExclusive` (248).

### 3.4 Publication and crash recovery

Extracting a crate is **not** atomic-rename. Cargo unpacks into the final dir,
then writes `.cargo-ok` (`{"v":1}`) with `create_new`. A dir without a valid
`.cargo-ok` is wiped and re-extracted (`sources/registry/mod.rs:555-611`).
This is safe only because unpacking holds `DownloadExclusive`. The marker file
is the "commit record".

### 3.5 Target/build-dir lock (`src/compiler/layout.rs:265-336`, `locking.rs`)

- Classic: `.cargo-build-lock` **exclusive** for the whole build, so one cargo
  per build dir. A **shared** `.cargo-lock` is also taken, to exclude old cargos
  that only know that file.
- Unstable `-Zfine-grain-locking`: the build dir lock becomes shared, and
  `LockManager` takes per-unit flocks. Shared means "being read as a
  dependency"; upgrade to exclusive while compiling; downgrade back after
  (`compiler/locking.rs:19-80`). This is per-entry reader/writer locking with
  kernel locks.

---

## 4. ccache

- **Layout.** `cache_dir/<h0>/<h1>/<hash…>` (up to 3 levels, moved deeper as a
  directory fills: `move_to_wanted_cache_level`), plus per-level stats files and
  `cache_dir/lock/` (`src/ccache/storage/local/localstorage.cpp:1608-1632`).
  The key is a hash of the compiler inputs. A key can be overwritten
  (`Overwrite::yes`), so entries are not strictly immutable.
- **Publish.** `AtomicFile`: write to a temp, then take the level-2 **content
  lock**, then rename (`commit`), then update size counters, then unlock
  (547-600, commit at 570). The lock covers the counters, not the rename.
- **Read.** No lock. `read_file` reads the whole entry into memory, then calls
  `util::set_timestamps(path)` "to save file from LRU cleanup" (507-545, touch at
  523). If the file is gone, it is a miss; other errors count as
  `local_storage_error`.
- **Cleanup.** `perform_automatic_cleanup` (1239-1335) runs right after a store.
  It try-locks `lock/auto_cleanup`; if busy, "Somebody else is already
  performing automatic cleanup". It reads counters **without** content locks
  ("precision is not important"), picks the fullest of 16 level-2 dirs, locks
  only that one, re-reads its counters under the lock, then trims it to 90%
  **by file count**, oldest mtime first (`clean_dir`, 338-420; sort at 396-398).
  Temp files older than 1 hour are deleted too (357-360). Each cleanup works on
  a small shard, so its cost is spread over many compiler runs.
- **Locks across processes, without flock.** `util/lockfile.cpp`: the lock is a
  `symlink(content → name.lock)`, where the content is
  `host-pid-tid-timestamp`. A sibling `name.alive` file's mtime is the
  heartbeat. Long-held locks get a keep-alive thread that touches it every
  500 ms (`longlivedlockfilemanager.cpp:30`). A lock whose heartbeat has not
  moved for **2 s** (`k_staleness_limit`, lockfile.cpp:51) **and** whose content
  hasn't changed is broken (343-368). The code admits two breakers can both win
  (355-366). This works on NFS and across hosts, at the cost of the
  time-based break.
- **Read-only users.** `read_only` config (from memory; not re-checked here)
  turns off writes. With no touch, a read-only reader's hits do not keep entries
  alive.
- **Lesson.** A reader that reads the **whole** file in one go and treats ENOENT
  as a miss needs no protection on POSIX. An open fd survives unlink. The
  danger is only for readers that look up a path and open it later, or read
  several files that must match.

---

## 5. sccache

- **Model.** One server process per user (a TCP port or UDS). The local disk
  cache is an **in-memory LRU** (`src/lru_disk_cache/mod.rs`) behind a `Mutex`
  in that server (`src/cache/disk.rs:36-41`).
- **Startup scan** (`init`, `lru_disk_cache/mod.rs:221-250`): walk the dir, sort
  by mtime (`get_all_files`, 75-105), and add entries to the LRU in that order.
  It **deletes every `.sccachetmp*` file it finds**, including ones another
  live server may be writing right now.
- **Eviction** (`make_space`, 257-285) happens inline on insert. It unlinks LRU
  files and tolerates `NotFound` "Sometimes the file has already been removed …
  https://github.com/mozilla/sccache/issues/2092" (266-277). Any other error
  **panics**. Two servers on one dir each keep their own LRU and size count,
  and each evicts on its own view. Nothing coordinates them.
- **Publish.** Write a `tempfile` in the cache root, then `persist` (rename)
  (`commit`, 385-405).
- **Read.** `get_file` touches atime+mtime, then opens (419-430). **Read-only
  mode** uses `get_untouched` (445-449): it updates only the in-memory LRU order
  and never writes file times (`disk.rs:76-85`). So a read-only cache's reads do
  not count as use on disk.
- **Unprotected window (same as the sparkles gap).** In client-side mode,
  `IpcStorage::get` asks the server for a path (`StorageGetPath`), then opens it
  in the client (`src/cache/ipc_storage.rs:73-83`). Between the RPC reply and
  the `open`, the server may evict the file. The `open` then fails with an
  error, not a miss.

---

## 6. Turborepo

`crates/turborepo-cache/src/fs.rs` is plain files with three files per entry:
`<hash>.tar.zst`, `<hash>-meta.json`, `<hash>-manifest.json`.

- **Publish.** Temp sibling `.<hash>.tar.zst.<pid>.<n>.tmp`, then rename
  (`put_archive`, 338-365). Sidecars are written the same way (284-306). The
  three files are published **one by one**, not as one unit.
- **Read.** `lookup` checks the archive exists, then reads the manifest and meta
  (131-184). `restore` opens the archive and maps `NotFound` to a miss
  (186-230). Once open, unlink can't hurt it. But a missing `-meta.json`
  surfaces as an error, not a miss (`CacheMetadata::read` with `?`).
- **No touch on hit.** Nothing updates mtime on a read (only tests call
  `set_file_mtime`). So the "LRU" phase sorts by **write** time. In practice it
  is FIFO.
- **Eviction** (`evict_cache_dir`, 375-510). `CacheMultiplexer::new` spawns a
  thread at the start of **every** run when `cacheMaxAge`/`cacheMaxSize` are
  set (`multiplexer.rs:75-89`). No lock. Phase 1: TTL by archive mtime.
  Phase 2: delete oldest until under size. Temp files are only deleted after
  1 h, "to avoid racing with in-progress writes from concurrent processes"
  (417-431). An entry's three files are deleted one by one (514-532).
- **Bottom line.** Two runs can evict at once, and a reader can see half an
  entry. Errors are best-effort and ignored.

---

## 7. Answers to the brief's questions, side by side

1. **Layout / addressing / immutability.** Bazel CAS, ccache and Turborepo
   archives are addressed by content or action hash. Mutable-by-key cases:
   Bazel AC (last rename wins), ccache with `Overwrite::yes`, Cargo src dirs
   (re-extracted if `.cargo-ok` is bad). Buck2 tracks paths, not hashes.
2. **Publish.** Everyone except Cargo's unpacking uses temp + rename. Cargo uses
   "write in place under an exclusive lock, then create a marker file". None
   uses `RENAME_NOREPLACE`/link-based first-wins. They overwrite (fine for
   content-addressed data) or check-then-skip (Bazel CAS, ccache `Overwrite::no`).
3. **Reader protection.** Kernel locks held for the whole command (Cargo
   `Shared`, Bazel repo contents cache, Bazel install base). An in-process
   gate/lease in a single owner daemon (Buck2). Nothing (Bazel disk cache,
   ccache, sccache, Turborepo).
4. **Read vs keep-alive rights.** Cargo is the only one where a user with
   read-only access can still **hold** (shared `flock` on an `O_RDONLY` fd)
   while being unable to **record use**, and only when the lock file already
   exists and locking works: otherwise Cargo proceeds without a lock
   (`cache_lock.rs:217-235`, `flock.rs:369-391`), so this is best effort, not
   a guaranteed hold. sccache's read-only mode records use
   only in memory. Bazel's and ccache's touch-on-read cannot be done by a user
   without write access.
5. **Holder liveness.** Kernel locks release on death (Cargo, Bazel). Buck2:
   the daemon is the holder. ccache: a 2 s heartbeat file, then break. No one
   uses pid + start-time checks except Bazel's lock file, and that is for humans.
6. **Recency.** File mtime touched on read (Bazel, ccache, sccache RW). A sqlite
   last-use table with batching and coarse resolution (Cargo 5 min, Buck2
   buffered). Write time only (Turborepo). Holding is never "use" in any of
   them: a held lock or lease never moves recency. Recency moves only when a
   command actually needs the entry.
7. **GC.** Mark-free scan + sort + delete everywhere. Exclusion: only-one-GC
   locks (Bazel `gc/lock`, ccache `auto_cleanup`), GC-vs-readers locks (Cargo,
   Bazel repo cache), or GC yields to any command (Buck2). Optimistic re-check
   before delete: Bazel (mtime unchanged), Buck2 v2 (path still as scanned and
   not held), ccache (re-read counters under the shard lock).
8. **Crash recovery.** Temp dirs swept by age (ccache 1 h, Turborepo 1 h, sccache
   at startup, which is unsafe). Bazel/Install-base `*.deleted` and `_trash`
   finished by the next GC. Cargo's `.cargo-ok` marker. Buck2 throws away its DB
   on any mismatch.
9. **Known races admitted in code.** Bazel disk cache GC vs reads (61-68); Bazel
   install base vs old binaries (115-117); Cargo vs pre-1.74 cargos (66-82);
   ccache two lock breakers (355-366); sccache file already removed (#2092),
   startup deleting live temp files, and IPC path-then-open; Turborepo
   unlocked concurrent eviction and non-atomic three-file entries.

---

## Lessons for sparkles

Sparkles' design (rename publish, per-holder journals as roots, mark +
re-check + trash eviction, pid+start+namespace liveness) is already stricter
than every CAS-style cache here. It is closest to Bazel's repo contents cache
and Cargo, but without a global lock. What to adopt or avoid:

1. **Adopt Cargo's "adding is not mutating".** Cargo lets downloads run
   alongside readers because they only add new files; only deletion needs to
   exclude readers. Sparkles already does this (publish never needs the GC
   protocol). Write it into the spec as a named rule, so a future "repair in
   place" feature can't break it quietly.

2. **Close the read-only gap with a kernel lock as a fallback hold.** Cargo
   shows a reader without write rights can still hold: `flock(LOCK_SH)` on a
   file opened `O_RDONLY` works. Suggestion: a read-only store (e.g. `ci cache
explain`) takes a shared OFD lock on a fixed `store.lock` (created by any
   writer) for the length of its read. The collector takes that lock
   **exclusive with try-only**, just around its rename-to-trash step, and skips
   the round if busy (like Cargo's opportunistic `auto_gc` and Bazel's
   per-shard `tryGet`). This gives the "Hold" right without needing write access
   to `holders/`. The kernel releases it on death, so it needs no pid checks.
   Use OFD locks, not POSIX `fcntl` locks (Bazel's comment: any `close()` drops
   POSIX locks). Skip it on NFS, as Cargo does. If this is too heavy, fall back
   to item 4.

3. **"Holding is not using" matches every system studied.** No tool lets a held
   lock or lease move recency. Recency moves only when a command needs the
   entry (Cargo: the build needed the package; Bazel/ccache: a hit). Take Cargo's
   **coarse resolution** too: skip a recency write if the last one is under N
   minutes old. That keeps the journal-mtime touches cheap.

4. **Make "vanished" a miss everywhere, as a second line of defence.** Bazel
   (`FileNotFoundException → CacheNotFoundException`) and ccache do this.
   Turborepo does it only when opening the archive (`fs.rs:199-205`); a
   missing `-meta.json` is read with `?` and surfaces as an error, even after
   the archive has already been restored (`fs.rs:49-52, 215-219`). A lease-less reader (today's `cache explain`) should read each entry
   through one open fd, and map ENOENT at open, or a moved entry, to "not in
   store". It should never fail. On POSIX, once the fd is open, a move to trash
   can't hurt it. Avoid sccache's "get a path now, open it later" shape.

5. **If an entry is more than one file, publish and delete it as one unit.**
   Turborepo's three-file entries and Bazel's AC→CAS references show the
   problem. Sparkles already moves whole entries with one rename. Keep it that
   way. If an entry ever points at another entry (like AC → CAS), copy Bazel:
   touch the referrer **before** its referents so LRU never strands a reference,
   and treat a referrer with a missing referent as a miss.

6. **Let GC yield and work in small pieces.** Bazel's repo cache locks one hash
   dir at a time; ccache cleans one of 256 shards per run; Buck2 stops deleting
   the moment any command arrives. Sparkles' per-key `.moving-<holder>` mark is
   already fine-grained. Add a "stop between keys if a foreground `ci` started"
   check. Run GC opportunistically: Cargo runs it at most once a day and only
   when it gets the lock without waiting; Bazel only after 5 min idle.

7. **Re-validate right before the destructive step.** Bazel re-stats the mtime;
   Buck2 v2 checks "still what the scan saw and nobody holds or awaits it".
   Sparkles' "mark, then re-read all journals" is the stronger form of this.
   Keep the rule that the collector never waits for a holder; it just skips the
   key (Buck2 v2: "never waits for a lease and never gets ahead of a request
   that does").

8. **Don't copy time-based lock breaking.** ccache breaks a lock after 2 s of no
   heartbeat, and admits two breakers can both win. Sparkles' pid + start time
   - namespace check is safer on one machine. Keep heartbeats only as an extra
     signal if a store is ever shared across hosts.

9. **Don't sweep staging by name alone.** sccache's startup deletes every temp
   file, including ones another live server is writing. Turborepo and ccache
   wait 1 h. Sparkles should sweep `staging/` only for owners that are proven
   dead (by the same holder identity), or past a long age.

10. **Treat any index as rebuildable.** Buck2 throws away its sqlite DB on any
    mismatch; Cargo has `sync_db_with_files` for drift. Cargo also avoids sqlite
    WAL because it breaks on network mounts. If sparkles adds a recency index
    beside the journals, it should be a cache of the filesystem truth, never the
    truth itself.

11. **Testing idea from Buck2.** `strict_leases` deletes an entry the moment its
    last lease drops, so a reader that outlives its lease fails in tests instead
    of "working by luck". A sparkles test mode where GC runs after every lease
    release, ignoring recency, would catch readers that skip the lease protocol.

12. **Offline caution (Cargo).** Cargo turns auto-GC off when offline, so it
    won't delete things a user can't fetch again. For sparkles, results can be
    rebuilt, so this matters less. It does matter for any store entry fetched
    from outside (a downloaded toolchain or source), if those ever live in the
    same store.
