# The Nix family: how concurrent processes read, write and garbage-collect one store

## Changelog

- 2026-12-04, corrected after review 1 (finding 19): the lock-file staleness
  trick (1.2) and lesson 5 said the `"d"` marker is written before unlink. Nix
  and Lix both unlink first, then write the marker through the still-open
  locked descriptor; Lix detects staleness by `st_nlink == 0`.
- 2026-12-04, corrected after review 1 (finding 19): the namespace note (1.5)
  said a container sharing `/nix` is handled correctly. The `flock` liveness
  test works across PID namespaces, but the bare-pid temp-roots file name does
  not: a same-pid process in another namespace unlinks (Nix) or renames over
  (Lix) a live roots file. Lesson 4 now says the name must be unique too.

Sources read (all local clones, read-only):

| System                         | Clone                                                  | Commit                                                  |
| ------------------------------ | ------------------------------------------------------ | ------------------------------------------------------- |
| Nix (C++)                      | `/home/zlx/code/repos/nix/nix`                         | `06a0bfb7e76c26dce81083685028a9592a6c1b45` (2026-12-03) |
| Lix                            | `/home/zlx/code/repos/cpp/lix` (new shallow clone)     | `011a292bda9a02d44433b0d85fd570453f865173` (2026-12-01) |
| Guix daemon                    | `/home/zlx/code/repos/scheme/guix` (new shallow clone) | `bbf254bacccd1f36618ae19ab72556afd1d9d220` (2026-12-04) |
| Snix                           | `/home/zlx/code/repos/snix/snix`                       | `c27950ab360b92bbb8f2ca246efd0ed895ce1e58` (2026-11-07) |
| sparkles spec (for comparison) | `/home/zlx/code/repos/mine/sparkles-graph-canon`       | `e1d985ae9`                                             |

Line numbers below refer to those commits. Paths for Nix are relative to the
Nix clone unless stated. Anything not read in code is marked **(memory)**.

---

## 1. Nix (C++, `NixOS/nix`)

### 1.1 Layout and immutability

- **What is stored.** Each store object is a directory or file at
  `/nix/store/<hash>-<name>`. The hash is either an _input address_ (a hash of
  the build recipe, i.e. an action key) or a _content address_ (a hash of the
  bytes). Both kinds live side by side in one flat directory.
- **Validity lives in SQLite, not on disk.** A path is "valid" only once it has
  a row in `/nix/var/nix/db/db.sqlite` (`registerValidPath`,
  `src/libstore/local-store.cc:981`). A directory on disk without a row is
  _invalid_ and is treated as garbage.
- **Immutable once valid.** Published paths are made read-only and their
  timestamps are reset (canonicalisation). They are never edited in place.
  Two exceptions change files _under_ a valid path without changing content:
  - `nix-store --optimise` / `auto-optimise-store` swaps a file for a hard link
    to an identical file in `/nix/store/.links/<content-hash>`
    (`src/libstore/optimise-store.cc:267-286`, an atomic `rename` of a temp link
    over the file).
  - `--repair` deletes and re-creates a path (`local-store.cc:1183-1189`); the
    daemon refuses repair from untrusted users (`daemon.cc:458-460, 543-547`)
    because "repairing is not atomic".
- **Side state.** `gcroots/`, `profiles/` (permanent roots, as symlinks),
  `temproots/<pid>` (per-process temporary roots), `gc.lock`, `db/big-lock`,
  `gc-socket/socket`, `db/reserved` (a spare file deleted at GC start so SQLite
  can work on a full disk, `local-store.cc:204-229` and `gc.cc:403-404`).

### 1.2 Publication

`LocalStore::addToStore` (`local-store.cc:1083-1223`) is the model:

1. `addTempRoot(info.path)` first (`:1089`) — the path is protected from GC
   before it even exists.
2. Take a per-path lock: `flock` on `<path>.lock` (`:1093-1101`; lock code in
   `src/libstore/unix/pathlocks.cc:72-127`).
3. Check validity again under the lock (`:1104`): another process may have
   produced it meanwhile. If so, do nothing — **the loser simply uses the
   winner's copy**; nothing is compared.
4. Unpack into a private temp directory _inside the store_,
   `tmp-XXXX`, which is itself held with an `flock` so GC skips it
   (`createTempDirInStore`, `:1442-1460`; GC side `gc.cc:578-585`).
5. Verify NAR hash, size and content address (`:1128-1176`).
6. `deletePath(realPath)` (left-overs from a crash), then **one `rename`** into
   place (`:1183-1189`). On overlayfs `EXDEV` it falls back to a non-atomic
   copy and warns (`:1190-1201`, NixOS/nix#6262).
7. Optional `fsync` (`fsync-store-paths`), then `registerValidPath` — the
   SQLite commit is the real publication point (`:1211-1216`).
8. Unlock and delete the lock file (`setDeletion(true)`, `:1221`).

Builds follow the same shape: lock the output paths (`build/derivation-building-goal.cc:466-492`),
re-check validity ("someone beat us to it", `:494-505`), delete stale invalid
outputs (`:509-518`), build, register.

**Lock-file staleness trick** (`unix/pathlocks.cc:27-37, 109-119`): a process
that deletes a lock file, while still holding its lock, first unlinks it and
then writes one byte `"d"` through its still-open descriptor (`tryUnlink(path);`
then `writeFull(desc, "d");`, `:33-34`). A waiter that
finally gets the lock checks `st_size != 0`; if so, the file was unlinked under
it and it retries on a fresh file. Both steps happen under the lock, so no
waiter can observe the gap between them. This lets lock files be removed without a
race. Nix uses the same trick for temp-root files (`gc.cc:74-81, 210-215`;
the collector also unlinks first, then writes, `:212-213`). Lix does the same
in the same order (`cpp/lix@011a292bda9a lix/libstore/pathlocks.cc:239-241`,
`lix/libstore/gc.cc:241-242`), but its waiter tests `st_nlink == 0` instead and
writes `"d"` only "for compatibility" with other implementations
(`lix/libstore/pathlocks.cc:115-128`).

### 1.3 Reader protection: temporary roots + global GC lock + a socket

There are three kinds of roots:

- **Permanent roots:** symlinks under `/nix/var/nix/gcroots` and `profiles`
  pointing into the store (`gc.cc:308-318`, scanned by `findRoots`,
  `:232-306`).
- **Indirect roots:** `gcroots/auto/<sha1(path)>` → a symlink anywhere on the
  file system (e.g. `./result`) → the store path (`gc.cc:48-53`). If the
  user's symlink is gone, GC deletes the `auto/` entry (`:264-270`).
- **Temporary roots:** store paths a _running process_ is using, appended to
  `temproots/<pid>` (`gc.cc:85-174`).
- **Runtime roots:** on Linux, GC scans `/proc/*/{exe,cwd,fd,maps,environ}` and
  optionally runs `lsof` (`src/libstore/local-gc.cc:55-135`), so a running
  program keeps its own binaries alive even with no root. Permission errors are
  ignored, so as non-root this sees only your own processes.

**The protocol (since "Non-blocking garbage collector", commit `8614cf133`,
2021-08-16):**

Client side, `addTempRoots` (`gc.cc:85-174`):

1. Make sure `temproots/<pid>` exists and hold a **write `flock`** on it for the
   life of the process (`createTempRootsFile`, `:55-83`). The held lock is the
   "I am alive" signal.
2. Try a **shared, non-blocking** lock on `gc.lock` (`:106`).
   - **Got it** → no GC is running. Append the paths (NUL-terminated) to the
     temp-roots file while _still holding_ the shared lock (`:161-173`). GC
     cannot start in between, so the next GC will read them.
   - **Failed** → a GC holds `gc.lock` exclusively. Connect to
     `gc-socket/socket`, send each path, and **wait for a `1` ack** before
     continuing (`:112-141`). On `ECONNREFUSED`/`ENOENT` (GC has the lock but
     the socket is not up yet, or GC just exited) sleep 100 ms and retry
     (`:120-128`); on a broken pipe, retry (`:142-155`). Then also append to the
     file.
3. **After the root is registered, the caller re-checks that the path is
   valid** (e.g. `addToStore` at `local-store.cc:1089-1091`). The root only
   guarantees "not deleted from now on"; it may already be gone.

Collector side, `collectGarbage` (`gc.cc:372-922`):

1. Take `gc.lock` **exclusively, blocking** (`:409-410`). Only one GC at a time;
   new clients now fall through to the socket.
2. Start the socket server thread (`:418-532`). Each received path's hash part
   goes into a shared `tempRoots` set. **If that exact path is the one being
   deleted right now (`pending`), the handler waits** for the deletion to
   finish before acking (`:514-517`) — so the client's re-check then sees
   "invalid" and rebuilds/re-substitutes it, rather than racing the delete.
3. Read permanent + runtime roots (`:547-551`), then every temp-roots file
   (`:556-560`). A temp-roots file whose write lock _can_ be taken belongs to a
   dead process: it is unlinked and marked `"d"` (`:210-215`).
4. For each store entry, BFS over **referrers** (who depends on me), plus
   derivers/outputs under `keep-outputs`/`keep-derivations` (`:608-741`). If any
   visited path is a root or temp root, the whole set is alive. Before visiting
   a path it sets `pending = hash` under the shared mutex (`:694-703`).
5. Delete the visited set in topological order (`:742-782`). **Each path is
   checked against `tempRoots` again and marked `pending` just before deletion**
   (`:746-766`). This was added in March 2026 (commit `87716847d`, PR
   NixOS/nix#15992): before it, a root that arrived for a path already visited
   in the BFS was ignored and the path deleted anyway.
6. Deletion = `invalidatePathChecked` (SQLite: refuses if a valid referrer
   still exists, throws `PathInUse`, `local-store.cc:1465-1486`) then
   `deletePath` from disk. A `PathInUse` here is logged as `BUG:`
   (`gc.cc:776-780`, open issue NixOS/nix#11923).

So in the steady state, **adding a root never blocks on GC** except for the
one path currently being deleted. This is the mechanism to compare most
closely with sparkles' mark/lease handshake: Nix's `pending` is a one-slot
"moving" mark, and the ack is the "one side always sees the other" guarantee.

### 1.4 Read rights vs keep-alive rights

- **Unprivileged users on a multi-user install** cannot write the store at all.
  They talk to `nix-daemon`. Each client connection gets a forked worker
  process; `AddTempRoot`/`AddTempRoots` are allowed for **every** client
  (`daemon.cc:720-736`) and land in _that worker's_ `temproots/<pid>` file. The
  roots therefore live exactly as long as the connection. Keep-alive is a
  right everyone has; it is mediated by the daemon, not granted as file
  permissions.
- `AddPermRoot` via the daemon needs a trusted user (`daemon.cc:738-751`), but
  the error says to just create it client-side; `AddIndirectRoot` is allowed
  for all (`:753-762`). `FindRoots` returns _censored_ root names to untrusted
  users (`:771-775`, `censored` at `gc.cc:176`). `CollectGarbage` is allowed
  for all, but `ignoreLiveness` is refused (`daemon.cc:825-826`): any user can
  free garbage, nobody can delete live paths through the daemon.
- **Read-only local store** (`?read-only=true`, experimental): opens SQLite as
  `immutable`, takes no `big-lock`, and **`addTempRoots` is a no-op**
  (`gc.cc:87-91`: "nothing can be deleted anyways"). The setting's own docs
  warn: "Do not use this unless the filesystem is read-only … Using it when the
  filesystem is writable can cause incorrect query results or corruption
  errors if the database is changed by another process"
  (`src/libstore/include/nix/store/local-store.hh:110-126`). **Nix has the same
  gap sparkles has**: a reader that cannot write cannot hold anything, and Nix
  answers it only by declaring the store must really be immutable.
- `verifyStore` takes a **shared** `gc.lock` (blocking) for its whole run so
  it sees a consistent snapshot (`local-store.cc:1492-1495`) — i.e. it just
  blocks GC instead of holding roots. This is the "reader blocks the
  collector" option, used only for a rare admin operation.

### 1.5 Liveness of holders

All liveness is **kernel-released `flock`**:

- temp-roots file: owner holds a write lock forever; GC tries a non-blocking
  write lock and, if it succeeds, the owner is dead (`gc.cc:207-215`).
- `tmp-*` staging dirs: locked by their creator; GC skips locked ones
  (`gc.cc:578-585`).
- `<path>.lock` output locks and `gc.lock`: released on process death.

There are no TTLs, no pid+start-time checks, and no namespace logic. Files are
named by bare pid (`local-store.cc:136`); a new process with a recycled pid
deletes the old file on start, without taking its lock first ("It _must_ be
stale", `gc.cc:63-67`) — safe only while pids are unique among the processes
sharing the store, which holds within one PID namespace... except within one
process, see 1.9.

Note on namespaces **(reasoning, not tested)**: two things must be kept apart.
The _liveness test_ (`flock`) works across PID namespaces on a shared file
system — a real advantage over pid-based checks. The _file name_ does not:
two live processes in different PID namespaces sharing `/nix` can have the
same pid, so the second one's start-up `tryUnlink(fnTempRoots)` unlinks the
first one's live roots file, and the collector then never sees those temp
roots. Lix has the same naming (`cpp/lix@011a292bda9a
lix/libstore/local-store.cc:103`) and installs its file by `rename` over that
name (`lix/libstore/gc.cc:117`), which replaces a same-named live file just
the same. So a container sharing `/nix` with a separate PID namespace is
**not** handled correctly by the temp-roots scheme. Over NFS, `flock`
semantics are weaker **(memory)**.

### 1.6 Recency / eviction policy

**Nix has no LRU.** `collectGarbage` walks the store in `readdir` order
(`gc.cc:830-849`) and deletes every unreachable path, stopping only when
`max-freed` bytes are freed (`:596-599`). Automatic GC (`min-free`/`max-free`,
`autoGC`, `gc.cc:924-1013`) runs in a background thread when free space drops
below `min-free`, and is triggered from `addToStore` (`local-store.cc:1207`).
Nothing records reads or uses. "Age" exists only for profile generations
(`--delete-older-than`), which removes roots, not store paths **(memory)**.
Holding a root never counts as use, because there is no "use".

### 1.7 GC algorithm and concurrency

- Reachability mark-sweep from roots, done backwards (from each candidate,
  over referrers) so it can stop early.
- **One collector at a time** (exclusive `gc.lock`), but **writers and readers
  run concurrently** with it (the socket path). A build that starts during GC
  is tested by `tests/functional/gc-non-blocking.sh` (uses two FIFO sync
  points, `_NIX_TEST_GC_SYNC_1/2`, `gc.cc:412-415, 562-564`) and
  `gc-concurrent.sh` (a build running during GC keeps its inputs).
- Roots added during GC: via the socket, into the shared set; the per-path
  `pending` wait closes the "root arrives while that very path is being
  deleted" race.
- `.links` cleanup (dedup): after GC, any `.links/<hash>` with link count 1 is
  unlinked (`gc.cc:868-904`). The code itself notes a race:
  "FIXME: race condition with optimisePath(): we might see a link count of 1
  just before optimisePath() increases the link count" (`:870-872`). The
  optimiser tolerates the link vanishing (`optimise-store.cc:219-222, 259-263`).
  The worst outcome is a lost dedup, not lost data: the file's inode survives
  through its other hard link. **Inode link counts are a kernel-maintained
  refcount**, which is why this race is harmless.

### 1.8 Corruption and crash recovery

- A half-written object never becomes valid: content goes to a locked `tmp-*`
  dir, is verified, then renamed, then registered. A crash leaves either an
  unlocked `tmp-*` dir or an on-disk-but-invalid path; both are garbage to the
  next GC, and a later `addToStore` deletes a stale invalid path before
  renaming (`local-store.cc:1183`).
- `nix-store --verify [--check-contents] [--repair]` re-hashes paths and
  `.links` entries; a corrupt `.links` file is removed with `--repair`
  (`local-store.cc:1497-1515`). `optimisePath` also drops a `.links` entry whose
  size differs (`optimise-store.cc:170-186`).
- SQLite gives crash safety for the validity table; the schema-upgrade path
  takes `big-lock` exclusively, everything else shares it
  (`local-store.cc:238-258, 270-280`).

### 1.9 Known bugs and races

| Issue                                                                                                                                                                   | Status at `06a0bfb`                                                                                                                                                                                                                                                                                           | Source                                       |
| ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------- |
| A root sent for a path already visited by the BFS was ignored; path deleted                                                                                             | **Fixed** 2026-03 by re-checking before each delete                                                                                                                                                                                                                                                           | commit `87716847d`, `gc.cc:746-766`          |
| Fetchers and the eval cache used store paths without any temp root (TOCTOU between `isValidPath` and use) — "path does not exist" during concurrent GC + flake eval     | **Fixed** 2026-03                                                                                                                                                                                                                                                                                             | commit `0b29401e5`                           |
| Two `LocalStore` objects in one process share `temproots/<pid>`; the second one's `createTempRootsFile` unlinks the first's file, so the first's roots become invisible | Fixed in `0b29401e5` (pid+counter names), then **reverted** in `c1cc521d2` (2026-07-13) because older Nix could not parse the new names. At HEAD the file is again `temproots/<pid>` (`local-store.cc:136`) with the unlink-if-exists at `gc.cc:63-67`. **By my reading the bug is back**; I did not test it. | git log                                      |
| GC tries to invalidate a path that still has a valid referrer (`PathInUse`)                                                                                             | **Open**, cannot be reproduced; logged as `BUG:`                                                                                                                                                                                                                                                              | NixOS/nix#11923 (`gh` read), `gc.cc:776-780` |
| `.links` link-count race with the optimiser                                                                                                                             | Known FIXME; harmless (dedup lost)                                                                                                                                                                                                                                                                            | `gc.cc:870-872`                              |
| Crash in the roots server when a client disconnects and its fd number is reused                                                                                         | Fixed                                                                                                                                                                                                                                                                                                         | commit `6699a4aac`, `gc.cc:468-478`          |
| overlayfs `EXDEV` makes the publishing rename a non-atomic copy                                                                                                         | Worked around                                                                                                                                                                                                                                                                                                 | NixOS/nix#6262, `local-store.cc:1190-1201`   |

The pattern: the core protocol was sound, but **every caller that forgot to
take a temp root before using a path was a bug**, and those were found one by
one over years. The protection is opt-in per call site.

---

## 2. Lix (Nix fork)

Lix keeps **the same protocol** as modern Nix: shared non-blocking `gc.lock`,
fall back to the `gc-socket`, per-path `pending` (`lix/libstore/gc.cc:130-200,
440-600`). It refactors it into a `GCOperation` class on KJ async promises.

One difference matters: Lix's deletion loop (`lix/libstore/gc.cc:802-815`)
does **not** have Nix's March 2026 re-check of `tempRoots` before each delete.
It checks only during the BFS (`markPendingIfPresent`, `:488-499, 763`). So
**by my reading Lix still has the race Nix fixed in `87716847d`** (a root sent
for an already-visited path is acked but the path is deleted). Not tested.
Lix also reports `PathInUse` as "now in use" and skips, citing NixOS/nix#11923
and lix#621 (`:808-812`). No other protocol change found.

## 3. Guix daemon (older Nix fork)

Guix still runs **the pre-2021 Nix protocol**, which is stop-the-world for
root adders (`nix/libstore/gc.cc` in the Guix clone):

- `addTempRoot` (`:146-197`): create the temp-roots file under a _shared_
  `gc.lock`, hold a **read** lock on it, and for each new root **upgrade to a
  write lock**, append, downgrade.
- GC (`:640-680`): take `gc.lock` exclusively, then take a **read lock on every
  temp-roots file** (`readTempRoots`, `:203-245`) and keep them all until the
  end. Any process that tries to add a root blocks on the upgrade until GC
  finishes. "After this point the set of roots or temporary roots cannot
  increase, since we hold locks on everything" (`:677-680`).
- **Trash directory**: dead directories are `rename`d into
  `/gnu/store/trash` while holding the lock, and the trash is deleted only
  after the lock is released (`:436-466, 766-772`). The comment: "so that
  later (when we're not holding the global GC lock) we can delete the path
  without being afraid that the path has become alive again". On
  `EXDEV`/`ENOSPC` it deletes in place.
- Runtime roots come from running `guix gc --list-busy` (Scheme code) instead
  of C++ `/proc` scanning (`:336-355`).
- `.lock` and `.chroot` files next to a temp-rooted path are kept
  (`isActiveTempFile`, `:381-386, 538-542`).

Guix shows the simpler, correct-but-blocking design, and that a **rename into
trash shortens the critical section** to the cheap part (the same trick
sparkles uses).

## 4. Snix (Rust reimplementation)

**Snix has no garbage collection.** Its own docs say so:
"There currently is no garbage collection implemented … Implementing proper
GC is on the roadmap, but due to the different backends involved and
transitive dependencies slightly more involved, requiring some planning"
(`web/content/docs/guides/binary-cache.md:258-265`); the public cache box:
"Snix currently doesn't have garbage collection. If we run out of disk space,
we might … delete everything" (`ops/machines/snix-cache/README.md:37-38`). Its
Nix-daemon front end accepts `AddTempRoot`/`AddIndirectRoot` and only logs
"Would create a temp GC root … but snix do not support those yet"
(`snix/nix-daemon/src/lib.rs:217-231`).

What it does have, relevant to the _write_ side:

- **Layout (castore).** Three content-addressed layers, all keyed by BLAKE3:
  - chunks at `{base}/chunks/b3/<2 bytes>/<digest>`, zstd-compressed
    (`snix/castore/src/chunkstore/object_store.rs:17-51`);
  - blob metadata (the list of chunks of a file) in a blob store
    (`blobstore/object_store.rs:92-100`);
  - directories (Merkle nodes) in a `DirectoryService` (redb, object store,
    Bigtable, gRPC; `directoryservice/mod.rs`).
  - On top, the **PathInfoService** maps a Nix store path's hash to a root node
    plus references and NAR hash (`snix/store/src/pathinfoservice/`); this is
    the only _action-addressed_ (name-addressed) layer.
- **Publication by ordering, not by rename.** Everything below PathInfo is
  addressed by its own hash, so writing the same object twice is harmless
  (plain `put`, no "first wins" needed). Directory closures are uploaded
  **leaves to root** and validated so a parent never references a missing
  child (`directoryservice/order_validator.rs`, `LeavesToRoot`; redb putter
  `directoryservice/redb.rs:239-300`); the PathInfo row is written last in one
  redb transaction (`pathinfoservice/redb.rs:174-194`). Readers fetching a
  closure get it **root to leaves** and validate each node is connected
  (`order_validator.rs:51-66`).
- **Verification on read.** A chunk read from the object store is re-hashed and
  compared with its digest (`chunkstore/object_store.rs:66-85`).
- `object_store`'s local-file backend writes to a temp file and renames
  **(memory; crate source not available locally)**.
- `LruPathInfoService` (`pathinfoservice/lru.rs`) is an **in-memory cache**
  combinator, not store eviction.

Why GC is hard for Snix, and what it tells us: once chunks and directories are
shared across path infos, deleting a path info means **reference counting or
a mark-sweep across backends** (S3, Bigtable, gRPC) that have no common lock or
`flock`. Without a GC, there is no reader-protection problem at all — and that
is the only reason Snix has none.

---

## 5. Answers to the brief's ten questions, side by side

| #                    | Nix                                                                                               | Lix                              | Guix                                       | Snix                                                 |
| -------------------- | ------------------------------------------------------------------------------------------------- | -------------------------------- | ------------------------------------------ | ---------------------------------------------------- |
| 1 Layout             | flat store, input- or content-addressed; validity in SQLite; immutable                            | = Nix                            | = Nix                                      | BLAKE3 chunks/blobs/dirs + PathInfo index; immutable |
| 2 Publish            | temp root → path lock → re-check → tmp dir → verify → rename → register; loser reuses winner      | = Nix                            | = Nix (older)                              | idempotent CA puts, leaves first, PathInfo last      |
| 3 Reader protection  | temp roots + shared `gc.lock` + socket handshake + `pending`                                      | = Nix, without the 2026 re-check | temp roots, GC read-locks every roots file | none needed (no GC)                                  |
| 4 Read vs keep-alive | everyone may add temp roots via daemon; read-only store holds nothing and must truly be immutable | = Nix                            | daemon-mediated                            | n/a                                                  |
| 5 Holder liveness    | kernel `flock` on the roots file                                                                  | = Nix                            | = Nix                                      | n/a                                                  |
| 6 Recency            | none; readdir order + `max-freed`                                                                 | none                             | none                                       | none (in-memory LRU cache only)                      |
| 7 GC                 | backwards mark-sweep; one collector; concurrent clients                                           | same                             | stop-the-world for root adders; trash      | none                                                 |
| 8 Corruption         | verify before publish; `--verify --repair`                                                        | = Nix                            | = Nix                                      | hash check on every chunk read                       |
| 9 Known races        | see 1.9                                                                                           | missing re-check; #11923         | blocking, not racy                         | n/a                                                  |

---

## 6. Lessons for sparkles

Compared against BGS2–BGS7 of `docs/specs/build-primitives/build-graph/SPEC.md`
at `e1d985ae9`.

**Confirmations — sparkles already does what Nix learned the hard way.**

1. **"Lease, then re-check" is the right order.** Nix's rule is: register the
   temp root, _then_ check validity (`local-store.cc:1089-1104`); the root only
   promises "not deleted from now on". Sparkles' lookup (lease → check mark →
   check exists) is the same rule. Keep it.
2. **First-rename-wins with re-check under the winner is what Nix does**
   (re-check validity after taking the lock; "someone beat us to it"). Sparkles
   goes further by comparing digests and reporting nondeterminism (BGS3). Nix
   does not compare at all.
3. **Rename into trash, delete later** (Guix, `gc.cc:436-466, 766-772`) is the
   same as sparkles' `trash/`. Guix's reason is exactly sparkles': do the
   cheap, atomic step while the decision is fresh, the slow delete after.

**Adopt.**

4. **Use kernel-released locks for holder liveness, at least on Linux.** Nix
   never checks pids: each process holds a write `flock` on its own roots file,
   and the collector's non-blocking `flock` attempt _is_ the liveness test
   (`gc.cc:207-215`). This is immune to pid reuse, to start-time clock
   questions, and the lock test works across PID namespaces on one host. The
   file _name_ must still be unique across namespaces: Nix's bare-pid name is
   not (see 1.5), so do not copy it. Sparkles could hold
   an `flock` on `holders/<holder>` for the process's life and treat
   "lock obtainable" as "holder gone", keeping pid+start-time+namespace only as
   a fallback (e.g. file systems where `flock` is unreliable). It would remove
   the "another namespace counts as running forever" limitation in BGS4.
5. **Mark a lock-like file stale while still holding its lock.** Nix unlinks
   the file first and then writes the `"d"` byte through the still-open locked
   descriptor (`pathlocks.cc:33-34`, `gc.cc:212-213`); Lix does the same and
   detects staleness by `st_nlink == 0`. Either check lets a waiter detect it is
   holding a lock on an unlinked file. If sparkles adds `flock`s to journals or
   marks, copy this.
6. **Answer the read-only gap the way the daemon does, not the way
   `read-only=true` does.** Nix's read-only store simply holds nothing and is
   documented as safe only on a truly immutable file system
   (`local-store.hh:110-126`). For sparkles' `ci cache explain` that is not
   true (other `ci` processes evict). Two Nix-family options:
   - **Hold without writing to the store:** the daemon pattern — a reader
     without write rights asks a process that has them to hold for it, for the
     life of the connection. Sparkles has no daemon, but the same split fits the
     proposed rights model: _Hold_ = append to one's own journal only. Granting
     a separate, writable `holders/` directory (or one per user) while the rest
     is read-only would give read-only clients keep-alive.
   - **Block the collector instead:** `verifyStore` takes the GC lock _shared_
     for its whole run (`local-store.cc:1492-1495`). A read-only reader could take
     a shared `flock` on a store-wide file (a read lock needs only read
     permission on Linux `flock`), and eviction takes it exclusively per batch.
     Cheap to add for a rare tool like `cache explain`; unsuitable for hot paths
     because it stalls eviction.
   - Otherwise, a read-only reader must treat every read as possibly
     disappearing: open file descriptors keep data alive after a rename/unlink,
     so open all needed files first, then check the entry was not marked or
     moved, and retry or report a miss if it was.
7. **Make "who protects this read?" a single choke point.** Nix's recent bugs
   (`0b29401e5`) were call sites that read a store path without taking a temp
   root first. Sparkles should keep the rule that _every_ access to
   `results/<key>` goes through one lookup function that leases first, and test
   for it (a lint or a debug-mode assertion that a key is leased before its
   files are opened).
8. **Add a "reserved space" file.** Nix keeps `db/reserved` (default 8 MiB
   **(memory for the size)**) and deletes it at GC start so the collector can
   run on a full disk (`local-store.cc:204-229`, `gc.cc:403-404`). Sparkles'
   eviction writes digest records and renames; on a 100 % full disk the record
   write can fail. A small reserve file freed before an emergency eviction
   (BGS5 "On a full disk") makes that path reliable.

**Avoid.**

9. **Avoid a single global collector lock as the only coordination.** Nix
   needs the socket server, the 100 ms connect-retry loop, the per-path
   `pending` condition variable, and still shipped the "visited but not
   re-checked" race until March 2026 (and Lix still has it). Sparkles'
   lock-free per-key mark + journal scan has no daemon thread and no socket,
   and its invariant ("at least one sees the other") is per key, so it cannot
   suffer the "checked during the walk, not at the delete" bug — _provided the
   mark is made before the journals are read and checked again at rename
   time_. Keep the check right next to the rename, as BGS5 steps 1–4 do.
10. **Do not name per-process files by pid alone.** Nix reverted its fix for
    two store objects in one process sharing `temproots/<pid>` (see 1.9),
    leaving the bug in place for compatibility. Sparkles already names
    journals by pid, start time, _store number in the process_ and namespace
    (BGS4); keep the store-number part — it is exactly the bug Nix has.
11. **Do not rely on "reading never counts" being acceptable for an LRU cache.**
    Nix can ignore recency because it is root-based: anything unrooted is
    garbage. Sparkles is a cache with a size bound, so it needs recency; the
    Nix family offers no model for it. On the proposal "holding is not using":
    Nix's split is relevant — temp roots (holding) never change what GC
    _prefers_, only what it _may_ delete. That supports separating the hold
    (a lease, protects) from the use (recency, orders eviction).

**Possibly adopt later.**

12. **Snix's order-of-writes publication** (children first, root last, each
    piece content-addressed so duplicates are harmless) is the alternative to
    one directory rename if sparkles ever deduplicates output files across
    results (like Nix's `.links`). If it does, copy Nix's lesson: let the
    kernel's inode link count be the refcount for shared files, so a race
    between dedup and eviction loses only sharing, never data
    (`gc.cc:868-904`, `optimise-store.cc:219-263`).

### What I could not verify

- I did not run any tests. The two "bug still present" claims (Nix's
  same-pid temp-roots file after the revert; Lix's missing re-check) come from
  reading the code at the stated commits.
- `gh` issue search returned nothing, so I could not survey the Nix/Lix issue
  trackers beyond #11923 (read) and PR #15992 (read).
- The `object_store` crate's atomic local write and the size of Nix's reserved
  space are from memory.
