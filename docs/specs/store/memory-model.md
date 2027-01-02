---
status: draft
owner: sparkles:store
reviewed: 2026-12-04
---

# `sparkles:store` — Memory model and sharing protocol

## Abstract

`sparkles:store` keeps build results on disk so that every build process on a
machine can reuse what any other produced. Many processes publish, read and
delete results in one directory at once, with no daemon and no global lock.
This specification treats that directory as a heap shared by processes:
results are immutable objects, keys are pointers, holds are roots and eviction
is the collector. It states the rights each process needs, the protocol that
keeps a result in use from disappearing, the file-system guarantees the
protocol relies on, and the test that would show each rule broken.

## Introduction

A build that has already compiled a file should not compile it again, even in
another worktree or another process. The build graph therefore publishes each
action's outputs into a store shared by every build of one user on one machine,
keyed by a digest of everything the action read. Builds run concurrently: two
may produce the same result at once, one may read a result while another
evicts it to stay under a size bound, and any of them may be killed at any
instruction.

What makes this hard is that the store has no server. Each process acts on the
file system directly, so every guarantee has to come from the order in which
processes create, rename and read files. A reader that opens a result while a
collector deletes it can link a binary from half of one result; a collector
that judges a live process dead can delete what that process is linking; a
crash between two steps can leave state that no later process understands.
Garbage-collected languages solve the same problem inside one address space.
Eelco Dolstra's account of Nix treats "the file system in an operating system
like memory in a running program"
([Taming Unix with Nix](https://www.tweag.io/blog/2022-07-14-taming-unix-with-nix/)),
and hazard pointers (Maged M. Michael, _Hazard Pointers: Safe Memory
Reclamation for Lock-Free Objects_, IEEE TPDS 15(6), 2004) show how threads
reclaim shared objects without a lock.

The store follows the hazard-pointer discipline on files. Each open store is
an **owner**, identified by a file it keeps locked. An owner that will use a
result first **holds** it: it announces the result's key by appending it to a
journal of its own, and then looks for a collector's mark on the key. A
**collector** (any process evicting, removing or replacing results) first
**marks** the key with a file of its own, then reads every announcement, and
moves the result into a trash directory only if none names it. Each side
writes before it reads, so at least one sees the other. Whether an owner still
runs is decided by the kernel lock it holds for its whole life, never by a
process id. Published results never change: a corrupt one is **condemned**,
by a file naming it, so that no new reader takes it, and is moved only when
nobody holds it. A process that cannot write may still **borrow** a result:
read it through one open directory handle and keep only the bytes.

This specification owns the store's on-disk layout and every rule by which
processes share it: keys, owners and their liveness, publication, holds,
borrowed reads, collection, corruption, recency, layout versions, crash
behaviour and the file systems it supports. It does not decide what a key
digests, when the build graph looks a result up, or which results a run may
reuse; the [build graph specification](../build-primitives/build-graph/SPEC.md)
owns those and refers here for the protocol. Stores on network file systems,
stores shared between machines or kernels, and Windows are out of scope; the
store refuses to share on what it cannot support, and a run then works without
it.

§1 defines the model and its terms, §2 the rights, §3 the layout. §4 holds the
requirements, grouped by the operation they govern. §5 proves that the
announce-and-mark handshake keeps a held result in place, and lists the
assumptions the proof uses. §6 traces each requirement to the test that would
falsify it, and §7 records the consequential decisions. The research behind
the design, and the reviews of this specification with the response to each
finding, are in `docs/research/store-concurrency/grounding/`.

## The contract at a glance

1. A published result is immutable. It leaves `results/` only by one rename
   into `trash/`, and nothing leaves `trash/` except by deletion.
2. Eviction never moves a result from under a live owner whose hold on it
   passed its check, the evicting owner included. Removal and replacement
   never move a result another live owner holds so; they may ignore their
   own owner's holds, on its word, carrying its hand-off count, that its
   consumers are done, and while none of its lookups of that key is in
   flight. (A hold announced after a collector's scan read past it does not
   stop that collector; that acquisition never uses the generation the
   collector moves. Its check sees the collector's mark and misses, unless
   the collector already removed its mark, in which case the acquisition
   can only reach a later generation.)
3. An owner is alive exactly while its owner file exists and the kernel lock
   on it is held: until the store closes, or the last process sharing that
   descriptor (itself, or a child it forked without `exec`) exits.
   A dead owner never becomes alive again: owner names are 128-bit random
   values, never reused short of a collision of that size.
4. A read without a hold returns the bytes of one published result, or a miss;
   never a mix of two results, and never a path into the store.
5. A corrupt result is condemned in place: new readers miss it, existing
   holders keep their paths, and it moves to `trash/` when nobody holds it.
6. A hold that passed its check keeps a result alive; only using it makes it
   recent.
7. A crashed process leaves nothing a live process must wait for, once no
   child it forked without `exec` still runs, and,
   because publication flushes before it renames, a machine failure leaves
   every published result complete or absent, on storage that honours a
   flush.

## 1. Model and terms

| Programming languages                      | The store                                                       |
| ------------------------------------------ | --------------------------------------------------------------- |
| An object being built, owned by one thread | An entry under `staging/`, private to its owner                 |
| Publishing an object to other threads      | The one no-replace rename into `results/<key>` (ST7)            |
| An immutable object                        | A **generation**: one published directory at `results/<key>`    |
| A pointer                                  | A **key**: it names whatever generation is published under it   |
| A weak pointer                             | A manifest: it may name a key with no generation, which misses  |
| A root (a hazard pointer)                  | A **hold**: a line in the owner's journal, or a lease file      |
| A borrowed reference that lasts one read   | A **borrow**: reads through one open directory handle (ST15)    |
| The collector                              | Eviction, removal, replacement and garbage collection           |
| A thread's identity                        | An **owner**: one open store, alive while its owner file locked |
| A tombstone left after freeing             | A digest record                                                 |

Terms used in a narrowed sense:

- **Key**: a name under which results are published. Successive generations
  can be published under one key, one at a time.
- **Generation**: one directory published at `results/<key>`. Its record
  carries a **generation id**, 32 random hexadecimal digits written when it is
  staged, which names it for as long as anything refers to it; while a handle
  to it is open, its device and inode identify it too. Two generations of one
  key are expected to hold the same bytes, but nothing relies on that.
- **Owner**: one opened, writable store instance. A process may open several;
  each is an owner. A read-only store is not an owner.
- **Hold**: an owner's announcement that it may use a key's generation until
  the owner releases it or ends. A hold covers every generation the key has
  while it lasts, and protects one from collection once its check (ST11
  step 2) has passed; before that, a collector whose scan already read past
  it may move the generation, and that acquisition never uses the generation
  moved: its check sees the mark and misses, or, once the mark is gone,
  finds a later generation or none.
- **Mark**: a collector's announcement,
  `leases/<key>/.moving-<owner>-<n>`, that it may move the key's generation;
  `<n>` is a counter of the owner's, so each collection's mark is its own.
- **Acquisition**: one hold being taken, from its announcement until the
  lookup misses, its result has been handed to the consumer that uses it, or
  its owner abandons it, having handed nothing out and closed what it
  opened, as a cancelled run does with the lookups it never reached (ST11).
- **Condemnation**: a file in `leases/<key>/` naming one generation as corrupt.
- **Use**: a lookup that serves a result to the build, or a publication.

## 2. Rights

A right is a set of store operations, granted by the type of the store value a
caller holds. An operation outside the caller's rights does not compile.

| Right       | Operations                                                                               | Writes                                                                                                                                                        |
| ----------- | ---------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Read**    | borrow (ST15), list entries, read records, explain                                       | nothing                                                                                                                                                       |
| **Hold**    | hold, release, record a use                                                              | its own journal and its own lease files                                                                                                                       |
| **Publish** | stage, install, write manifest lists, preimages and probe blocks, condemn                | its own `staging/` entries, `results/`, records, condemnations                                                                                                |
| **Collect** | mark, move to `trash/`, delete from `trash/`, reclaim dead owners, fold, collect layouts | marks, `trash/`, dead owners' files, `ended/`, `recency.log`, `records/`, `retiring/`, `prune-token`, `eviction-due`, condemnations it settles, older layouts |

A writable store has all four rights; a read-only store has Read only. Read
operations never write: a lookup that meets a dead owner's mark ignores it and
leaves it for a collector (ST4).

_Rationale:_ the rights are store operations, not attenuations of one directory
handle, because file-system rights cannot say "only one's own journal" or
"only a new name in `results/`" (review 1, finding 16).

## 3. Layout

A store is opened in a directory, its **top directory**: for the build graph,
`$XDG_CACHE_HOME/sparkles/build`; another consumer, such as `repo-stats`,
names its own. Each layout version `N` has a directory `v<N>/` and a lock file
`v<N>.lock` beside it. This specification defines layout 9. Published trees
are read-only (ST8), so deleting a top directory by hand needs
`chmod -R u+w <top>` before `rm -rf <top>`. Inside `v<N>/`:

| Path                                                                | Holds                                                                                                        |
| ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `owners/<owner>`                                                    | one file per live or unreclaimed owner, locked by it (ST3)                                                   |
| `journals/<owner>-<gen>`                                            | an owner's live journals: its holds and uses (ST12)                                                          |
| `ended/<owner>-<gen>`                                               | a released journal, kept for its uses until folded (ST26)                                                    |
| `recency.log`                                                       | folded use times (ST26)                                                                                      |
| `staging/<name>-<owner>-<n>`                                        | an entry being written, private to its owner                                                                 |
| `results/<key>/`                                                    | a generation: `record`, `diagnostics` (build graph BGA7) and `out/`; a blob: `record` and `out/blob` (BGS13) |
| `leases/<key>/`                                                     | marks, lease files (`<owner>-<n>`) and condemnations (ST33)                                                  |
| `trash/<name>`                                                      | generations moved out of `results/`, being deleted                                                           |
| `records/<key>`                                                     | the digest record of an evicted result                                                                       |
| `retiring/<owner>-<n>`                                              | a change that may make a manifest droppable, under way                                                       |
| `manifests/`, `preimages/`, `probes/`, `fast/`                      | the build graph's records (build graph BGS5, BGS8, BGS12)                                                    |
| `eviction-due`, `prune-token`, `pruned`, `last-used`, `clock-probe` | markers (ST10; build graph BGS5, BGS10)                                                                      |

## 4. Requirements

### 4.1 Keys and names

**ST1: Canonical keys.** Every key the store accepts **must** match
`[0-9a-z][0-9a-z-]{0,127}`. Every operation that takes a key **must** reject
any other with an error and touch nothing.

_Rationale:_ a key becomes a file name and a journal line. The grammar excludes
`#`, line breaks, `.`, `/` and upper case, so a key can never be mistaken for a
journal header, split into two lines, name a hidden or relative entry, or
collide with another key on a case-insensitive file system.

**ST2: Owner names.** An owner's name **must** be 32 lowercase hexadecimal
digits drawn from a cryptographic random source when the store opens, and the
owner **must** create its owner file with an exclusive create, choosing a new
name on a collision. Names carry no process id; the owner file's contents
(process id, start time, PID namespace, host name, a caller's label) are for
people reading `ci cache stats`, and no rule reads them.

_Rationale:_ the store already relies on 256-bit digests never colliding; a
128-bit random name is in the same class. Process ids are reused and differ
between PID namespaces, which made two holders indistinguishable.

### 4.2 Owners and liveness

**ST3: Lock before discoverable.** Opening a writable store **must** register
its owner in this order: create `owners/.new-<owner>` exclusively, take an
exclusive `flock` on it, then rename it to `owners/<owner>` without replacing.
The descriptor **must** be opened close-on-exec (`O_CLOEXEC`, never a later
`fcntl`) and stay open, locked, until the store closes. After the rename the
owner **must** open `owners/<owner>` without following links and check that
it is the file its locked descriptor names (same device and inode): garbage
collection may have removed the `.new-` file before it was locked, and
another opener drawing the same name may have created a new one in its
place. If the rename fails or the check does not match, the owner **must**
close that descriptor, remove nothing, and start over under a new name;
garbage collection removes the leftover file, whose lock it can take (ST6).
After a few attempts that fail with the same error it **must** report the
error and open no store.
An owner **must not** create a journal, lease file, mark, condemnation
or staging entry before the check.

**ST4: Liveness is the lock.** An owner is **alive** while `owners/<owner>`
exists and its lock is held. To judge one, a process **must** open
`owners/<owner>` read-only and try a shared, non-blocking `flock`:

- held by another (`EWOULDBLOCK`): alive;
- acquired: dead (the probe releases it at once);
- `owners/<owner>` absent: dead;
- any other outcome (permission, I/O error, an unlisted error): alive.

A `.new-<owner>` file is never an owner. A lookup that meets a mark or lease
file of a dead owner ignores it; only Collect removes it.

**ST5: Death is permanent.** Once an owner is dead it **must** stay dead:
nothing recreates `owners/<owner>` for a name that was ever registered (ST2,
ST3), so a process **may** remember that an owner is dead for as long as it
runs, for a name it learned from `owners/<owner>` itself or from an entry the
owner made (ST3 makes those only after registering). A judgement of "alive"
**may** be remembered for one collection pass only. Restoring a checkpointed
process (as CRIU does) breaks this rule and is unsupported.

**ST36: A forked child is not the owner.** Every operation on a store value
in a child forked without `exec` **must** fail without touching the store.
A store value records three things about the process that made it, and any
of them differing invalidates it, in the child and in every descendant
however it was forked:

- **a marker:** the address of a memory page the process maps, holding a
  nonzero value, which the kernel zeroes in every child that copies the
  address space, before any code runs there and whether or not the fork
  runs handlers (`MADV_WIPEONFORK` on Linux 4.14 and later; `minherit` with
  `INHERIT_ZERO` on FreeBSD; macOS has no such page, xnu offering no
  inheritance that zeroes one). A process that finds its page zeroed (a
  descendant) maps a page of its own before it makes or checks a store
  value, and never writes the page it inherited. That page stays mapped and
  zero, so the new one is at another address, and a store value naming the
  inherited page is refused in every descendant, deterministically: no
  random draw or clock reading is involved. A process for which no page
  could be set up (no wipe-on-fork, or the mapping or the advice refused)
  has marker 0, and the other two fields carry the check for the store
  values it makes;
- **a fork epoch,** which a handler the store registers to run in the child
  (`pthread_atfork`) moves;
- **the process id.**

For a store value made with a marker page, the marker alone suffices; the epoch and
the process id are kept for platforms without it. On macOS they suffice for
every fork through its C library, which runs handlers, and it has no PID
namespaces; what they miss there is a raw `fork` system call that skips
the handlers. There, neither alone
suffices (a child in a new PID namespace can have its parent's process id,
and a fork that runs no handlers, `clone` or glibc's `_Fork`, leaves the
epoch alone), and a lineage of such forks that brings back both (two forks
without handlers, the second into a new PID namespace where the
grandchild's id is its grandparent's) is not caught; nor is code that calls
the store in a child before the store's handler has run there. Both are
then the caller's to avoid. A process that shares its parent's memory (a
`vfork`, a `clone` with `CLONE_VM`) shares the marker too, and **must not**
call the store before it runs another program or exits. The check comes before the store takes any lock of
its own, since a mutex inherited across a fork may be held. Destroying
the inherited value in the child **must not** operate on any descriptor:
it closes, unlocks, releases and removes nothing, and leaves the
descriptors to close when the child exits or runs another program (they are
close-on-exec). A child that needs the store opens its own, but only with a
descriptor table of its own: a process that shares its table with another
process (a `clone` with `CLONE_FILES` and no `CLONE_VM`) **must not** open
a store until it has run another program or unshared the table.

The checks guard an operation's start; nothing guards an operation already
under way in the forking thread. A fork from inside a store operation (from
a signal handler that interrupted it, or from a callback the store called)
whose child returns into that operation is not supported, and is the
caller's to avoid. The store keeps its operations' state per thread: its
acquisition depth, its releases in progress and its count of operations in
progress. So no fiber **may** yield inside a store operation, a callback the
store calls (a selector, a hook) included: a fiber that did would leave that
state to another fiber of its thread, which would then pass as the same
operation (review 18, codex finding 18).
A caller on an event loop's fibers therefore runs every store operation
whole on a serial executor: one worker thread, which runs one operation at
a time without yielding, while only the asking fiber parks. A fiber's call
has no inline fallback: a full queue makes it wait for room, an interrupt
does not refuse it, and a fiber that cannot park (it holds a pinning lock)
must not call. So no fiber parks inside an operation, no two operations
share a thread's state, and a callback the store calls runs on that one
thread, never beside another operation's
(review 22).
The results belong to the caller, not to a thread: each fiber's travel
with its jobs (`takeResults`, `putResults`), are kept for it between them,
are taken back when an operation throws, and are read from its own copy;
the executor's thread keeps none between jobs. A store whose operations
themselves park fibers is a later design, which replaces this rule.
The count of operations in progress: each operation increments it before its fork check
and decrements it after its last effect, and the store's child handler
**must** end the child at once (`_exit`) when the forking context's count is
nonzero. A fork that runs no handlers is not caught. Only the forking
thread runs in the child, so operations of other threads never continue
there; a fiber parked inside a store operation on the forking thread does
not run in the child unless the child resumes it, which is the same
unsupported case. A fork that runs handlers from a context inside a store
operation (a crash reporter's, say) produces a child that exits at once.

_Rationale:_ a child that resumed a collection after its scan would perform
the rename its parent had authorised, possibly on a generation published
since (review 7, finding 1).
A store opened in a process that shares its parent's descriptor table puts
its owner descriptor in that table, where it outlives the child that opened
it and keeps a dead owner alive for as long as the parent runs (finding 9).
A `flock` belongs to the open file description, which a fork
shares: an explicit unlock, or a close that removes the owner file, from the
child would end the parent's registration while the parent works. Even a
plain close is unsafe: a child made by `clone` with `CLONE_FILES` shares
the parent's descriptor table, so closing its "copy" closes the parent's
descriptor, and with it possibly the lock
(review 6, finding 2).
`exec` gives such a child a private table before it closes close-on-exec
descriptors. The inherited descriptors keep the parent's lock held while the
child lives, which can only make a dead parent look alive and delay
reclamation.

**ST34: An owner stops before it dies.** An owner **must not** perform any
store operation once its owner file is removed or its lock descriptor closed.
Closing a store **must** first wait for every hold, publication, condemnation
and collection of that owner in flight to finish, then release (ST14), then
remove the owner file, then unlock the descriptor (`LOCK_UN`, which ends the
lock for every descriptor sharing its open file description, a forked
child's included), then close it. The explicit unlock makes the owner dead
even when its owner file could not be removed (ST31). Only the store's close
**may** unlock or close the descriptor. Every store operation of an owner
runs in a context that shares the owner's descriptor table (a thread of its
process, or a kernel worker acting for it, as io_uring's are), so none can
act after the table, and with it the lock, is gone.

_Rationale:_ other processes judge an owner dead as soon as its owner file is
gone or its lock is free (ST4); an owner thread still acting after that point
could move a held generation or publish a staging entry garbage collection is
deleting.

**ST6: Reclaiming the dead.** Garbage collection **must** remove a dead
owner's journals (to `ended/`), marks, lease files and staging entries, and
then its owner file, and **may** remove a `.new-<owner>` file whose lock it can
take. It **must not** remove anything of an owner it judged alive. A staging entry's directories
may be read-only (ST8): the removal makes each writable again, through
handles opened without following links, before it empties it, as deletion
from `trash/` does.

### 4.3 Publication

**ST7: Install without replacing.** A generation **must** be published by one
rename of a complete staging entry to `results/<key>` that fails if any entry
exists at that name, an empty directory included. The publisher **must** hold
the key and pass ST11's check before the rename, and **must** write a fresh
generation id into the staged record. A store on a file system without a
no-replace rename **must not** publish (ST32).

**ST8: Published means immutable.** No process **may** create, modify, rename
or remove anything beneath `results/<key>/`; the generation leaves only by a
rename of `results/<key>` itself into `trash/` (ST20). Publication **must**
refuse an output that is not a regular file or a directory, and a regular file
with more than one link, and **must** make every published regular file
read-only for everyone (mode `0444`, or `0555` when executable) before the
rename. The caller **must** guarantee that no process can still write the
outputs it publishes, the descendants of what it started included. The
store cannot check this; the build graph meets it by publishing an action's
outputs only after its process has exited, and by requiring of every action
that it leave no descendant able to write its outputs (build graph BGS2). An
action that breaks that requirement breaks this rule: its published bytes may
change after their digest was taken, and only a sampled rehash notices.
The caller **must** also guarantee that no process it started saw a write
error on an output and went on, and that no other process waits on an
output's writeback (`fsync`, `fdatasync`, `sync_file_range` with a wait
flag, or `msync` with `MS_SYNC`, on a descriptor or mapping of it) between
its writing and the publisher's opening of the description it hashes and
flushes through; starting writeback without waiting for it consumes
nothing. A wait after that open, through an independent description, cannot
take an error from the publisher's (each description keeps its own
cursor). One through the publisher's own description, or a duplicate of
it, would. So that description is the publication's alone: the store opens
it and hands it to nothing else, and no other code of the process waits on
it until the publication's flush has returned. The publisher opens it
close-on-exec, so a child that runs another
program drops it, but a child another thread forks without `exec` while it
is open inherits it. The caller **must** guarantee that such a child waits
on no inherited descriptor's writeback before it runs another program or
exits; the store cannot see that child. The build graph forks only to run
an action, which runs its program at once (BGS2). Linux reports a failed writeback of a file
once to each open file description that existed when it failed, but to one
opened later only while no flush has yet seen it (`lib/errseq.c`), so the
publisher's own flush, on a descriptor it opens after the action saw the
error, can succeed although the bytes it hashed never reached the disk. The build graph meets this by failing an action that
exits with a failure, and requires of every action that it fail when a
write or flush of an output fails (build graph BGS2). It meets the second
by writing outputs into a directory private to the run, which nothing
outside the action opens before publication; a process that does (a
backup or indexing daemon that flushes what it reads) breaks the
precondition, and the store cannot see it. A whole-system `sync` does not
break it: it does not consume a file's reported error.

One loss no precondition covers: Linux keeps an unseen writeback error
with the file's in-memory inode and forgets it when memory pressure evicts
that inode, and a later open then reads what the disk holds (old bytes, or
zeros of the same length) through a fresh inode whose flush succeeds. The
window opens when an output's last descriptor closes, possibly while its
action still runs, and lasts until the publisher opens the file. The
publisher **must** hash, and then flush, each file through one descriptor it
keeps open between the two, so no eviction falls between its hash and its
flush; an eviction after the flush cannot lose a reported error. What
remains is an eviction before the publisher's hash. The publisher then
hashes the bytes the disk holds and records their digest, so the record
describes the lost output exactly: no rehash, sampled or after a reboot,
ever disagrees, and the wrong output stays served until its result is
removed. The store accepts this: under it, a published result is the bytes
the disk held when it was hashed, not always the bytes its action wrote.
That weaker guarantee covers only outputs another process wrote, whose
intended bytes the publisher cannot know. When the publisher writes the
bytes itself from its caller's memory (a blob, build graph BGS13), it
**must** flush the file through the description that wrote it before
closing it, failing on an error, and record the digest of the caller's
bytes, not of a rereading: a lost write is then reported to the writer, or,
if the disk still drifts, every rehash disagrees with the record and
reports the blob `corrupt`.
Closing it needs the error checked where it is still kept: by the action
(a flush of each output before it closes it, which BGS2 does not require),
or by a file-system error fence covering the publications pending
(`syncfs` on a descriptor opened before the actions, which reports any
writeback error the file system recorded since, on Linux 5.8 and later
only: earlier kernels' `syncfs` reports none). Their cost against D3 is an
open question (§8).

_Rationale:_ a hard link or a retained writable descriptor would let bytes
under `results/` change after their digest was taken. The link count is cheap
to check; a descriptor in another process, possibly a daemon the action
left behind, is not, so it is the caller's precondition. Copying every
output into files no action can reach would remove the precondition at the
cost of a second copy of every result; it is not done. Read-only modes stop
an accidental write through a run's link. For the same reason every
directory beneath `results/<key>/` is made read-only (`0555`) before the
rename; only `results/<key>` itself stays writable, since moving a directory
needs write access to it (to rewrite its `..`), and deletion from `trash/`
or of an abandoned staging entry (ST6) makes each directory writable again
before it empties it. A failed publication that returns the outputs to its
caller (ST9) makes their directories writable again first; their files stay
read-only.

**ST9: Publication serves the run.** A publication **must** report success
only when its caller can read the outputs at the path it asked for: in the
build graph, when the run's output path links to the published or adopted
generation. If the outputs cannot be returned to where they were written after
a failed publication, or the link cannot be made after a successful one, the
publication **must** report failure, and the caller treats the action as
failed rather than silently continuing without outputs.

**ST10: Growth is signalled.** Each publication, each condemnation, and each
write of a manifest list, probe block or preimage, **must** create
`eviction-due` both before and after its rename (a condemnation: after it is
created). An eviction claims the marker by renaming it to
`eviction-due.<owner>` when it starts and removes its claim when it ends; a
collector that finds a dead owner's claim **must** rename it back to
`eviction-due`, not remove it. An eviction that ends with work left undone (a
held result over a bound, a held condemned generation, a key it skipped for
another collector's mark) **must** create `eviction-due` again before it
removes its claim.

_Rationale:_ the marker before the rename survives a crash between them; the
marker after it survives an eviction whose scan ended before the rename. One
case still loses the signal: an eviction claims the first marker and ends
before the rename, and the publisher dies before it writes the second. The
store then waits for its next growth, which only delays eviction: the bound
is eventual, not kept at every instant.

### 4.4 Holds

**ST11: Announce, then check.** To hold a key, an owner **must**:

1. **announce**: append the line `H <key>` to its current journal in writes
   that complete the line, or, when the journal cannot take it, create the
   lease file `leases/<key>/<owner>-<n>` exclusively, `<n>` a counter of the
   owner's that no other acquisition uses; and add the key to the owner's
   in-memory set of holds;
2. **check**: after the announcement completed, list `leases/<key>/` and find
   no mark of a live owner, its own marks included, except the mark made by
   the very operation that is holding; a replacement's publication
   acquisition, whose announcement preceded the replacement's scan, ignores
   every mark at its install (ST18);
3. **use**: only then open `results/<key>`, install a generation there, or
   hand its path to another process. An opened generation whose generation id
   a condemnation in the check's listing names is `corrupt` (ST24).

If step 1 fails, or step 2 finds a mark or cannot list an existing
directory, the lookup is a miss and nothing at `results/<key>` is used. A
batch of keys **may** be announced in one append; every key's line **must** be
complete before any key's check. A batch is one acquisition under ST14's
exclusion, admitted once before its first announcement, never key by key:
a release that waited for its first key could otherwise block its second
while it waits for the first to end
(review 16, finding 8).

Before step 1, a lookup **should** list `leases/<key>/` and, when a
condemnation is there, inspect the generation (ST19, read-only): if the
inspection reports it `condemned`, the lookup misses without announcing
anything; any other report goes on to step 1.

An acquisition that misses after its announcement **should** withdraw it:
append `D <key>` to the journal that has its `H <key>` line, or remove its
own lease file, and remove the key from the in-memory set once. It withdraws
only once it has definitely missed, has closed every handle it opened at
step 3, and has handed nothing to a consumer; a lookup that opened the
generation only to find it condemned or invalid withdraws too, but one that
found corruption and condemns it withdraws only once the condemnation has
ended, flushed or failed (ST23). An abandoned acquisition **may** withdraw at
the same point, or keep its hold until release. A batch
withdraws each key that missed, at the same point. Withdrawal is part of the
acquisition (ST14's exclusion covers it). A failed withdrawal leaves the hold
in place until release. The in-memory set counts each key's holds, so
withdrawing one leaves the owner's other holds of that key.

**ST33: The leases directory.** `leases/<key>/` is created by whoever first
needs to put a mark, lease file or condemnation in it, and **may** be removed
by anyone, by a removal that fails when it is not empty. A process creating an
entry in it **must** make sure the entry lands in the directory
`leases/<key>` names, in one of two ways. It creates it by its path relative
to `leases/` (`<key>/<name>`): the path is resolved at the creation, so a
directory removed meanwhile gives `ENOENT`. Or it creates it through a
handle to `leases/<key>/` and then checks that `leases/<key>` still names
that directory (same device and inode): once the entry is in it, the
directory cannot be removed, since it is not empty. Either way, on `ENOENT`
or a failed check it removes what it made, creates the directory again and
retries. Through a handle that is not checked, the entry could land in a
removed directory that no listing reaches. A `leases/<key>/` that does not
exist holds no mark and no condemnation.

**ST12: Journal format.** A journal is `journals/<owner>-<gen>`, created
exclusively, `<gen>` a decimal counter the owner increments per journal. Its
first line is `#sparkles-journal 1 <owner> <gen>`; every further line is
`H <key>` (a hold), `D <key>` (a withdrawn hold, ST11) or `U <seconds> <key>`
(a use, ST26). A journal holds a key while it has more `H <key>` lines than
`D <key>` lines. A reader **must** treat only the first line as the header
and ignore an incomplete last line. A journal with no complete first line
(empty, or its header cut short) holds nothing: no `H` line can complete
before the header's line break, and a read that starts after an `H` line
completed sees the header (A2). A complete first line that is not a
well-formed header for its own name makes the journal one the reader
cannot read (ST13: a hold on every key). A later complete line of an
unknown form is damage, since every line a layout writes has one of the
three forms (ST29): it too makes the journal one the reader cannot read on
this reading. It may be a torn read rather than damage: a read that
overlaps an append can return a complete line with stale bytes inside it,
since A2 promises only reads that start after the append completed. Such a
line holds its own append's bytes and zeros, from the page past the old end
of file; no key holds a zero byte (ST1), so a torn line never takes a known
form, and never names another key. So the
reader **must not** treat it as holding nothing. A journal damaged for good
blocks collections until its owner releases or dies, which takes the
journal out of `journals/` (ST6, ST14); that costs space, never safety. A `D` line is only ever written after an append that completed
its `H` line, in the same journal, so a sealed journal's count stays at least
as high as the holds it announces. Only the owner writes its
journals, from one thread at a time. After an append to a journal fails or
writes part of a line, the owner **must** never write that journal again: it
stays in `journals/`, still announcing its complete lines, and the owner
begins a new journal for later lines or, when it cannot, uses lease files. An
owner whose header append failed has announced nothing in that journal, and
**may** remove it. An owner therefore has one or more live journals.

**ST13: Collectors read every live announcement.** A collector's scan for
holds on a key **must** list `journals/` and `leases/<key>/` after its mark is
created, and for each entry of an owner it does not judge dead, read the
whole file and count its holds of the key (ST12), or each lease file's
existence, as a hold. For its own owner it **may** instead read the in-memory
set of holds, after its mark is created. Every access to that set, an
acquisition's addition, a withdrawal and a collector's reading alike,
**must** be made under one lock of the owner's: each side writes and then
reads the other's side, and without a common order both could miss (the
store-buffering pattern), and two counted updates made as separate loads
and stores could lose a hold; under one lock either
the addition comes first and the reading sees it, or the mark was created
before the addition and so before the acquisition's check, which sees the
mark. A journal or listing it cannot read
**must** count as a hold. A collector **may** cache a journal's parse keyed by
its name and the number of bytes it parsed, through the end of the last
complete line read from one descriptor, and later parse only the bytes after
that point, since a journal's name is never reused and its content only
grows. The cache **must not** advance past a line of an unknown form, nor
cache a journal with no complete first line: the next reading reads them
again, so a torn read (ST12) is never kept. A short read or an error while
extending a cached parse counts the key as held. A journal's size taken from
a separate `stat` **must not** key the cache.

**ST14: Release.** An owner releases its holds by moving its live journals to
`ended/`, removing its lease files and emptying its in-memory set; it **must**
begin its next journal before taking another hold, and a hold taken without a
journal uses lease files. Release **must** happen only after every consumer the owner handed a
path to has finished, and **must** exclude acquisitions: it waits for every
acquisition of its owner in flight to end, and no acquisition starts until
the release has ended. Whatever waits for an owner's operations in flight
(a release, a close, an own-hold removal or replacement) **must not** hold,
while it waits, a lock those operations need to finish, ST13's among them,
so the waits inside one owner never form a cycle. Closing follows ST34. When an owner dies with consumers
still running (a build killed while its compilers run on), those consumers
lose every guarantee: a collector may move their inputs, and nothing they
produce is published, since only their dead owner could publish it.

_Rationale:_ a hold that ends while a compiler still reads through it lets a
collector move the compiler's inputs; only the owner knows when its consumers
are done. A release that runs while another thread's acquisition sits
between its announcement and its use would move that announcement to
`ended/` before the acquisition uses what it announced, and the acquisition
could then hand out a path no announcement protects
(review 3, finding 1).

### 4.5 Borrowed reads

**ST15: Borrow for one read.** A process **may** read a generation without a
hold only as a borrow:

1. open `results/<key>` as a directory handle, refusing a symbolic link;
2. open every file it reads relative to that handle, refusing symbolic links
   at every component and anything but regular files;
3. validate the whole answer (record parsed, every required output present
   with its recorded type and size) before returning any of it;
4. list `leases/<key>/` and check that no condemnation names the record's
   generation id;
5. last of all, check that `results/<key>` is the directory the handle names
   (same device and inode).

Any failure, an inconclusive check included, is a miss and the partial answer
is discarded. A borrow **must**
return only bytes or open file handles, never a path into the store. An
answer that combines observations (a record and, later, a file it names)
**must** obtain them in one borrow, or reject the second borrow unless its
record is byte-identical to the first.

_Rationale:_ an open handle pins its directory, so a final identity match means
the directory stayed at `results/<key>` throughout (ST20 forbids moving it
back), and an immutable generation's children were never removed while it
stayed there. The identity check comes after the condemnation check because
a condemnation is removed only after its generation has moved (ST25): a
generation still in place at step 5 was in place at step 4, so any
condemnation of it made before step 4 was there to be seen. In the other
order a collector could move the condemned generation and remove its
condemnation between the two checks
(review 3, finding 4).

### 4.6 Lookup outcomes

**ST16: A lookup says why.** A lookup **must** report exactly one of:

| Outcome      | When                                                                                                  |
| ------------ | ----------------------------------------------------------------------------------------------------- |
| `hit`        | a complete, valid generation, read under a hold or a borrow                                           |
| `absent`     | no generation at `results/<key>`, or it moved during the read                                         |
| `busy`       | a live mark, the hold could not be taken, or the leases directory could not be read                   |
| `unreadable` | a permission or I/O error on something that exists                                                    |
| `other`      | the record is in a format version this build does not know                                            |
| `corrupt`    | the generation still at `results/<key>` (ST15 step 5) lacks its record or an output, or fails a check |

The first outcome that applies, in this order, is the one reported:

1. `busy`, from the check (ST11) or a borrow's condemnation listing that
   cannot be read, whether or not anything is at `results/<key>`;
2. `absent`, when `results/<key>` does not exist, or the generation the
   reading opened is no longer there at its final identity check;
3. `unreadable`, when opening or reading something that exists fails for
   permission or I/O (`EACCES`, `EPERM`, `EIO`, or an error not listed
   here): this says nothing wrong of the generation;
4. `other`, when the record is whole (its `end <digest>` line matches,
   ST35, checked first) and its version line, checked next, names a format
   this build does not know; nothing else in such a record is judged. Every
   record format of a layout keeps the version line's syntax and the `end`
   line, so an older build reads a newer record as `other`, never as
   malformed, and a damaged version line fails the digest and is cut short;
5. `corrupt`, when the generation is proven still in place and its record
   is missing (`ENOENT` under the open handle), cut short or malformed
   (ST35), or an output is missing or wrong, or a condemnation names it; or
   when `results/<key>` is not a directory, as two stats of the name report
   it, with one identity and neither a directory. No pin is needed for the
   outcome: every object that is not a directory is corrupt at a key,
   whichever object it is, so each stat alone shows a corrupt key at its
   instant; it says nothing of what the name held between them, and needs
   to: a collector acts only under its mark, after an inspection of its own
   (ST19), and a directory put there by the second stat is seen (the lookup
   then starts again, once). A stat that
   reports no identity is `unreadable`, never a move; a collector moves the
   entry only under its mark, after its own inspection (ST19);
6. `hit` otherwise.

A missing child is `corrupt` only when the final identity check shows the
generation still in place; otherwise it is `absent`. A cut-short result record
inside a generation in place makes the generation `corrupt`; a cut-short file
read on its own (a digest record, a manifest list) is absent as a file
(ST35). Only an `absent` result **may** be served by its digest record (build
graph BGS5); `busy`, `unreadable`, `corrupt` and `other` never are. The
digest record is part of the lookup of one key, which **must** find one
instant at which the key had no generation and that record: it opens
`records/<key>` (pinning that file) and validates its format, then finds
`results/<key>` absent, then checks that `records/<key>` is still the file
it pinned (same device and inode), and last of all checks that the
generation the record names as its source is not one this process refused
(ST23); any other result is a miss of the record. The refusals only
accumulate, and are read under the same lock that adds them, so a
generation not refused at that last check was not refused at the absence
either; a check made first could be overtaken by another thread's refusal
before the absence.
A record file is never renamed back once replaced, and a pinned file's
identity cannot be reused, so the record was in place throughout, at the
instant of the absence included. A caller that changes the key it looks up
(a different manifest) makes a new lookup; it never pairs one key's `absent`
with another's record. A blob
read (`readBlob`) **must** report `corrupt` exactly when its lookup did, or
when the blob's digest differs from its record.

### 4.7 Collection

**ST17: Mark, scan, move.** A collector **must** move a generation out of
`results/` only like this: create its mark `leases/<key>/.moving-<owner>-<n>`
exclusively, under a counter value no other collection of its owner uses;
scan for holds (ST13); if none, rename `results/<key>` to a unique name in
`trash/`; then remove its mark. Only the collection that created a mark
removes it, or garbage collection once its owner is dead. Collections of one
key by one owner **must** run one at a time. A live mark of another owner, found in the
same scan, **must** make it skip the key. A rename that fails (for example
`EXDEV`) **must** make it skip the key and report it. Eviction, removal,
replacement and the collection of condemned generations all follow this rule;
nothing else moves a generation.

**ST18: Own holds count.** Eviction **must** treat the collecting owner's own
holds as holds. Removal and replacement **may** ignore their own owner's holds,
and only those, on their caller's guarantee that no consumer it started still
uses the generation, and only while no other acquisition of their owner on
that key is in flight: they exclude every such acquisition, from before their
scan until their mark is removed, as release does (ST14). The caller's word
covers only the consumers started before it gave it: an acquisition of the
key that hands its result to a consumer after the word was given started
one the word does not cover, whether it ends before the removal begins or
while the removal waits for it. So the owner **must** count, per key, the
acquisitions that handed a result out, and the caller's word **must** carry
that count for the key, read when the word was given, after the consumers
it vouches for finished. A removal or replacement reads the count again
once its exclusion holds, and skips the key, as for another owner's hold,
when it differs from the word's. One given no word treats its owner's
holds as holds, as eviction does
(review 16, finding 1).
The count sees only consumers an acquisition hands a path to; the word also
promises that the caller starts no consumer from a path it already holds
(a link it made, a path it kept) until the removal or replacement ends,
which no count can see
(review 17, finding 10).
An acquisition counts its hand-off before it returns, so a count can
include a path not yet in its caller's hands: the word covers every
hand-off the count it carries includes, delivered or still on its way,
and a caller gives it only once each of those has reached its consumer
and that consumer finished, or will start none. Only an acquisition that
checked counts one: a lookup's hit, a checked hold, a publication. A
batch of checked holds (BGS12) counts each key it holds when it holds it,
before the caller decides which it will serve, so a key held and then not
served is counted too: a replacement given a word read before that skips
the key, which is the safe side; a count taken later would be no part of
the acquisition its owner's replacement excludes. An
announcement alone (`lease`) hands nothing out and counts none, and a
caller uses no path on its strength
(review 17, codex finding 5).
A replacement is
one operation, in this order: mark; exclude; announce its own publication's
hold (ST11 step 1; the one acquisition its exclusion admits); scan, which
ignores its owner's holds but skips the key, withdrawing that hold, on a
live hold or mark of another owner, as every collector does (ST17); create
its `retiring/` entry (ST21); inspect (ST19) and settle the digest record;
move, when the inspection reported `valid`, `condemned`, `invalid`, `wrong
kind` or `other` (a replacement moves what it cannot read, as an eviction
does); after `absent` there is nothing to move and it goes on; after
`inconclusive` it ends before the move. A replacement whose key holds no
generation, only a digest record (BGS5), settles that record under its mark
after checking other owners' holds, and does not read its word: a digest
record hands out no path, so
no hold, another owner's or its own, can be on anything it removes, and
an empty key holds no generation path a word could vouch for (codex review
24, on review 23). A replacement whose key holds neither moves and settles
nothing, so it checks no holds either: it goes on to the install, whose
check under the mark (ST11 step 2) and whose rename that never replaces
(ST7) decide it, whatever another owner announced on the empty key (codex
review 25). A repair, a replacement of one
generation found corrupt, moves only that generation: by its id, or, when
it had none, by the identity its directory had when the lookup saw it
(device, inode and change time). The latter narrows the move to the object
seen, without proving it: a directory made since at a reused inode within
one timestamp tick passes too. That object also has no readable id, so it
is no generation, and no lookup serves it; moving it loses nothing a
generation holds
(review 21, codex finding 5).
When it moved a condemned generation, flush `results/` and
`trash/`, inspect again under its mark (ST19), and on `absent` remove the
condemnation as ST24 and ST25 say; check (ST11 step 2, ignoring every mark); install; hand off; remove the
mark; replace the token and remove its `retiring/` entry (ST21). The hold
stays until release, as any publication's does. A replacement that stops
early ends this way, replacing the token and removing its `retiring/` entry
in every case once it has created one, unless a failed directory flush has stopped its
durable changes (ST31): it then leaves its `retiring/` entry, and any
condemnation it could not remove, for garbage collection to settle once it
is dead:

- **before the move** (a skip, a failed settlement or rename, an
  `inconclusive` inspection): it withdraws
  its hold, removes its mark, leaves the old generation in place, and
  reports that it replaced nothing (a settlement that removed a digest
  record before failing has removed it);
- **after the move, before the install** (a check that cannot list, a
  failed install rename): it withdraws its hold, removes its mark, returns
  the new outputs to its caller unpublished (ST9), and reports that the old
  generation is gone and nothing took its place; the key is free for any
  publication;
- **after the install, before the hand-off** (the run's link fails): it
  removes its mark and keeps its hold until release, as a publication that
  fails ST9 does, and reports failure.

A failure after the hand-off (removing the mark, replacing the token or
removing its `retiring/` entry) does not undo the replacement: it reports
that the new generation took the old one's place and was handed off, keeps
its hold, and reports the failure apart. A `retiring/` entry it could not
follow with a new token stays, so prunes neither certify nor skip until
the owner replaces the token or, once it is dead, garbage collection does
(ST21); a mark it could not remove is a live owner's until it dies, and
other collectors skip the key meanwhile.

_Rationale:_ an acquisition that has opened a generation but not yet handed
it to its consumer is a use the caller's guarantee cannot see; a replacement
then could install a new generation under the path that acquisition is
about to hand out
(review 3, finding 2).
Its install check may ignore every mark because its hold was announced
before its scan: a collector's mark made before that scan listed
`leases/<key>/` was seen by it, and the replacement skipped; a mark made
after it belongs to a collector whose scan begins after the announcement and
so finds the hold (§5, first case). Honouring such a mark would leave the
key empty after the old generation had already gone
(review 5, finding 10).
Announcing only at the install is not enough: a collector that read the
replacement's journal before the announcement and listed `leases/<key>/`
after the replacement removed its mark sees neither, and can move the new
generation from under the consumer it was handed to
(review 6, finding 1).

**ST19: Decide under the mark.** A collector that chose a generation by its
record (a removal by task, toolchain or key; an eviction by recency and size,
whose digest record it writes) **must** inspect the generation again after
making its mark, and move it only if the inspection still matches its
choice. An **inspection** is all five steps of a borrow (ST15) that reports
what it found instead of rejecting it, as one of the outcomes below. Like
a borrow it checks each output's type, size and execute bit against the
record, not its digest: an eviction copies the record's digests, as
publication took them, into the digest record without rehashing (only a
sampled hit and verification rehash, build graph BGS6), so `valid` means
"as recorded" in those terms. The one exception is a result's diagnostics,
which an eviction copies as bytes rather than digests (build graph BGS5):
every inspection reads them through their end, an empty file too, and
checks them against the record's size and digest, so one it cannot read is
`inconclusive`, never an empty stream (build graph BGA7):

| Inspection     | Found                                                                       | The collector                                                                     |
| -------------- | --------------------------------------------------------------------------- | --------------------------------------------------------------------------------- |
| `valid`        | record and every output as recorded, no condemnation                        | may move it; an eviction writes the digest record from this reading               |
| `condemned`    | a condemnation names it                                                     | may move it, writing no digest record                                             |
| `invalid`      | proven in place, its record missing or malformed or an output missing/wrong | may move it, writing no digest record                                             |
| `wrong kind`   | not a directory, at two stats of one identity (ST16)                        | may move it, writing no digest record                                             |
| `other`        | a record format this build does not know                                    | an eviction or replacement may move it, writing no digest record; others leave it |
| `absent`       | `results/<key>` does not exist (`ENOENT` at the key, `results/` opened)     | has nothing to move; may remove condemnations of the key (ST24)                   |
| `inconclusive` | a permission or I/O error, or it moved                                      | leaves it and reports it                                                          |

A `wrong kind` entry is decided without the condemnation listing: a
condemnation changes nothing a collector does with it, which moves it with
no digest record either way. Every other outcome that decides anything,
`other` but for the condemnation listing (a format this build does not
know names no generation it could match),
lists the condemnations after the outputs and ends with the final identity
check, and `absent` needs `results/` itself opened
(review 20, codex finding 4).

An `other` reading cannot tell which generation a condemnation names, so a
collector that reads `other` removes no condemnation; once it has moved
that generation, a later `absent` inspection lets it.

An eviction that chose an entry damaged or of another format has no id to
match it by: it moves the entry only when its directory's identity under
the mark (device, inode and change time) is the one it chose by, and
leaves it, inconclusive, when either reading has no change time. As for a
repair (ST18), that narrows the move to the object chosen without proving
it: an entry made since at a reused inode within one timestamp tick passes
too. Such an entry is itself damaged or of another format (a valid one is
never moved by a choice of either), so it names no generation this build
serves; its bytes are charged as the chosen entry's were, and the next
eviction measures it again
(review 25, codex).

Between the inspection and the rename a new generation can only be installed
after this one moved, since installation never replaces (ST7). An eviction
orders an `other` generation by its key's recency (ST26) and charges it the
bytes the file system reports for its tree, parsing nothing in it; lookups,
removals by task or toolchain, and verification leave it in place.

**ST20: Trash is one-way.** Nothing **may** be renamed out of `trash/`.
Deleting from `trash/` **may** happen at any time, by unlinking, once
`results/` and `trash/` have been flushed since the tree's rename into
`trash/` (ST31).

**ST21: The digest record goes with the generation.** Every move of a
generation out of `results/` settles its key's digest record first, under
the mark:

- an eviction of a generation its inspection found `valid` **must** first
  flush `results/`, so the generation's install is durable before any record
  of it is (A6), then write the digest record from that inspection, naming
  that generation's id, and flush it and `records/`. Without that first
  flush a power loss could keep the record and lose an install that was
  never flushed, and a condemnation made in between would then name no
  generation in place and pass for stale (ST24), while the record still
  served its generation; when that
  fails it skips the result, leaving it in place and reporting it, except
  for a full-disk eviction (build graph BGS5), which moves it as below;
- every other move (an eviction of a `condemned`, `invalid`, `wrong kind` or
  `other` generation, a full-disk eviction whose record write failed, a
  removal, a replacement, the determinism check's removal, a garbage
  collection) **must** first remove any `records/<key>` and flush
  `records/`, and skip the generation, reporting it, when that fails.

A removal that names a key, task, package or toolchain (build graph BGS7)
covers digest records as well as results: it removes every digest record
its selector matches, a key with no result included, under the key's mark,
and a generation published after that removal is a new one, which the
removal does not cover. Digest records carry what the selectors match on.
The selector is applied only under the key's mark, to what the removal
reads there; what it read before the mark only orders the work. Each name
of either listing that is a valid key ends in exactly one outcome, reported
to the caller; any outcome but **removed**, **not selected**, **another
format** and **nothing there** fails the removal:

The rows are in order of precedence: the first that applies decides.

| Under the key's mark                                     | `results/<key>`                                                                             | `records/<key>`                              | Outcome                                                                                                                                                                                                                                                                                                                                                                |
| -------------------------------------------------------- | ------------------------------------------------------------------------------------------- | -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| the mark cannot be made                                  | —                                                                                           | —                                            | **failed**: not marked                                                                                                                                                                                                                                                                                                                                                 |
| the key's marks cannot be listed                         | —                                                                                           | —                                            | **failed**: no competing mark seen, none ruled out                                                                                                                                                                                                                                                                                                                     |
| another collection marks the key                         | —                                                                                           | —                                            | **held**                                                                                                                                                                                                                                                                                                                                                               |
|                                                          | any                                                                                         | cannot be read                               | **failed**: the digest record could not be read; nothing moves, whatever the published side selects                                                                                                                                                                                                                                                                    |
|                                                          | read, selected                                                                              | read, absent, not selected or another format | the generation moves, inside a retirement that drops `records/<key>` first, whatever it selects (an extra miss at most): **removed**; a hold, or the owner's own hold without a matching word: **held**; the ST19 inspection under the mark finds it no longer selected: **not selected**; `inconclusive`: **failed**; the move or the record's drop fails: **failed** |
|                                                          | read, not selected                                                                          | read, selected                               | the digest record goes, inside a retirement: **removed**; it cannot: **failed**                                                                                                                                                                                                                                                                                        |
|                                                          | another format                                                                              | read, selected                               | the digest record goes, inside a retirement, and nothing of another format is touched: **another format**, the key still published (agy review 27); the record cannot go: **failed**                                                                                                                                                                                   |
|                                                          | read, not selected                                                                          | absent, not selected or another format       | **not selected**                                                                                                                                                                                                                                                                                                                                                       |
|                                                          | another format                                                                              | absent, not selected or another format       | **another format**; nothing of it is touched                                                                                                                                                                                                                                                                                                                           |
|                                                          | cannot be read (an I/O error, or a record of this format that does not parse as this key's) | read, selected                               | the digest record goes inside a retirement, as for an absent result: **failed** (what is published there could not be read)                                                                                                                                                                                                                                            |
|                                                          | cannot be read                                                                              | absent, not selected or another format       | **failed**: what is published there could not be read                                                                                                                                                                                                                                                                                                                  |
|                                                          | absent                                                                                      | read, selected                               | the digest record goes inside a retirement, unless a result was published meanwhile (**failed**: published while being removed): **removed**                                                                                                                                                                                                                           |
|                                                          | absent                                                                                      | read, not selected, or another format        | **not selected** or **another format**                                                                                                                                                                                                                                                                                                                                 |
|                                                          | absent                                                                                      | absent                                       | **nothing there** (both found gone: the key moved, or another removal took it)                                                                                                                                                                                                                                                                                         |
| the mark cannot be removed, or the retirement cannot end | —                                                                                           | —                                            | the outcome above stands, and the removal reports a problem of its own, so it fails                                                                                                                                                                                                                                                                                    |

A name in either listing that is no valid key (a probe directory, ST32) is
no result and is skipped. A key that a selected generation leaves on
`records/` alone because the eviction that wrote its record ran between the
listings is decided by the `absent` rows.
It **must** list `results/` before `records/`, and decide every key from
either listing under its own mark, reading both `results/<key>` and
`records/<key>` again there and removing what matches: an eviction writes a
key's digest record before it moves the key's result, so a key that leaves
`results/` after the first listing is in `records/` by the second, and one
that leaves after the second has its record by the time the remover's mark
is in place, since an evictor writes a record only under a mark that the
remover's scan sees, or after a scan that sees the remover's mark and skips.
A key it skips for any reason (a hold, another owner's mark, an
`inconclusive` inspection) is reported, and the removal does not report
success, and nor does one whose listing of `results/` or `records/` failed
or ended early. It reports success only once what it removed, and what it
found already gone, is durable: it flushes `records/`, `results/` and
`trash/` after its last key, whether or not it changed anything itself,
since a key it found absent may have been removed by another process that
died before its own flush. So a reboot never brings back what a successful
removal reported gone.

Whenever a move or a removal leaves a key with neither a result nor a digest
record, which can make a manifest droppable (build graph BGS5), the process
**must** first create `retiring/<owner>-<n>` exclusively and flush it, then
make the change, then replace `prune-token` and flush it, and only then
remove its `retiring/` entry; a removal of a digest record under the
records' bound does the same, and makes it under the key's mark, leaving
a key another collection marks: an eviction between its digest record
and its move would otherwise lose the record after a prune saw its result,
and then move the result with no retirement of its own
(review 17, codex finding 16).
A prune drops a manifest only when its result and its digest record were
each observed absent; the two observations are made one after the other,
so a key that moved between them (a result published after the first, its
old digest record dropped before the second) can lose its manifest while
always available in one place or the other. That is an extra miss, the
compile recorded anew, never a wrong hit, and the token the move replaced
keeps that scan from certifying
(review 18, codex finding 14).
A prune **must** certify a scan (write the
token it read before the scan into `pruned`) only when, after the scan,
`retiring/` lists no entry and then, read after that listing, the token is
unchanged; it **may** skip a prune only when `retiring/` lists no entry,
then it reads `pruned`, and last of all it reads the token and finds it
equal: a certificate can name only a token already issued, and tokens are
never reused, so a token read after `pruned` that equals it was current
from the certificate's write to that read. Reading the token first would
let a retirement replace it, and a stale certificate name it, between the
two reads. Before it writes `pruned` it **must** flush
every manifest list it rewrote and `manifests/` (covering the lists it
removed), so a crash cannot keep a certificate and lose the edits it
certifies. Garbage collection replaces the token,
flushes it, and only then removes a dead owner's `retiring/` entry. An
unreadable `retiring/` counts as an entry. Every token written is new: 32
random hexadecimal digits, as an owner's name is (ST2).

A manifest-list write that keeps entries read before a prune (build graph
BGS5) can put back a manifest the prune dropped after it certified; the
next prune then skips it until the token next changes. So can a prune that
kept a list because it saw a generation not yet durable, which a crash then
loses. Each costs a kept manifest and a miss, never a wrong hit, and is
accepted.

_Rationale:_ an older digest record left behind by a move would serve the
key as soon as it is `absent` (ST16), so a removed or corrupt result would
come back as a digest-only hit
(review 4, finding 5).
A change still under way is visible as its `retiring/` entry, and a
finished one as a new token. What matters is whether a certificate can
authorize a skip, which it does only while its token is current: one that
finds an entry after its scan does not certify; one that read a token
before a change replaced it can still write a certificate (the change may
finish between its last read and its write), but that certificate names a
token no longer current, so no prune skips on it; and one whose certificate
names the change's own token began its scan after the change was made, so
it saw the change, even if the change's entry was still there when it
began. The entry is
flushed, so a change cut short by a crash or by its owner's death keeps
prunes running until garbage collection replaces the token, after which the
next prune scans again. Replacing a token before the change, as the store
did, could not tell a prune that a change had begun and then stopped
(review 6, finding 8).

**ST22: Honest reclaim.** An eviction that reclaims **must** count only the
bytes of trees it actually removed, and report free space only as the file
system reports it afterwards.

### 4.8 Corruption

**ST23: Condemn in place.** A process with Publish that finds a generation
`corrupt` (ST16) **must** create `leases/<key>/.condemned-<generation id>`
naming that generation, flush it, `leases/<key>/` and `leases/` (whoever
created `leases/<key>/`, which may never have been flushed), and **must
not** move the generation. It
**must** hold the key (ST11) from before the reading that found the
corruption until the condemnation has ended, so a collector that marks the
key in between finds the hold; a process that cannot take the hold reports
the corruption and condemns nothing. A condemnation ends one of two ways:
flushed, or failed, when its creation or a flush fails. A failed one is
reported, the finder does not serve the generation, and a condemnation file
that was created stays (other lookups still see it until a reboot may lose
it); the finder then withdraws or keeps its hold as ST11 allows, and a later
detection retries. Creating an existing condemnation succeeds. The process that found the
corruption **must** remember the generation (the store's top directory
identity, the layout, the key and the generation id) as refused for as
long as it runs, in a set its threads read and add to under one lock,
before it reports the corruption, whether or not its condemnation
succeeded, and every path
of that process that serves a generation (ST24) **must** refuse it, in
every store value and run of that process on that layout; so **must** a
digest-only hit (ST16), whose record names the generation it was taken
from, since another process that never saw the corruption can evict the
generation and write that record. Its inspections
(ST19) report such a generation `condemned`, so its own eviction writes no
digest record from it, and a lookup of it that the refusal ends retries the
condemnation, as a later detection does. A generation
proven in place whose record is missing or malformed (ST16, item 5), or lacks a generation
id, is condemned as `.condemned-unidentified`, which names
whatever generation at the key has no id; a record that cannot be read for
permission or I/O is `unreadable` and is not condemned. A read-only store
reports what it would condemn and writes nothing. When the condemnation
cannot be created (a full disk), the process that found the corruption
**must** not serve the generation and **must** report it; other processes
can serve it until a condemnation is recorded, which a later detection
retries.

**ST24: Condemned is unusable.** Every path that serves a generation (a
lookup's use, a borrow's final check, the whole-run record's holds (build graph
BGS12), and a losing publisher's adoption (build graph BGS3)) **must** treat a
generation named by a condemnation in its listing of `leases/<key>/` (ST11's
check, ST15's step 4) as `corrupt`, and **must not** serve it (one whose record format this build
does not know is reported `other`, ST16, which comes first: it cannot tell
which generation a condemnation names, and serves it no more than a
condemned one); one condemned
after that listing is the condemnation-after-H2 case of §5. A
condemnation naming no generation at `results/<key>` is stale and is
ignored. Every removal of a condemnation, stale or not, by whichever
collector, **must** happen under that collector's mark, after an inspection
under the mark (ST19) reports `absent`, or reads a generation whose id the
condemnation does not name, and after `results/` and `trash/` are then
flushed; an `inconclusive` or `other` inspection, or a failed flush, leaves
it in place.

_Rationale:_ the move that made a condemnation stale may not be durable: its
collector can die before flushing, and a second collector that removed the
condemnation without a flush could, after a power loss, leave the moved
generation back in place without it
(review 6, finding 3).

**ST25: Condemned moves when free.** Eviction and garbage collection **must**
try to collect every condemned generation first, by ST17, whatever its
recency. A collector that moved a condemned generation, by eviction,
removal or replacement, **must** remove its condemnation after `results/` and
`trash/` have been flushed following the move (ST24, ST31), and before it
removes its mark; the key is then free for a new publication. It removes
`.condemned-unidentified` by the same rule as any condemnation (ST24): after
an `absent` inspection, or one that reads a generation with an id. A
condemned generation held by
others stays, and the eviction leaves `eviction-due` behind (ST10), so a
later one tries again. Lookups that check for a condemnation before they
announce (ST11) add no holds, and one that raced it withdraws, so the
generation moves at the first collection that may move it and finds no hold,
no other live mark and an inspection that lets it move (ST19: garbage
collection leaves a generation it reads as `other`); under a stream
of lookups that each race a new condemnation that moment can be delayed, and
the specification promises only that it comes once the key is left alone.

_Rationale:_ a corrupt generation's bytes are wrong for every reader, but a
compiler already reading through a held path cannot be told; moving it would
turn its wrong input into a missing one mid-link. A condemned generation stops
new readers at once and leaves with the last hold. A consumer that read the
corrupt bytes before the condemnation may still publish results derived from
them; detection is sampled, and `ci cache verify` and removal are the remedy.

### 4.9 Recency

**ST26: Use, not hold, dates a result.** A result's recency **must** be the
latest of: the times in `U <seconds> <key>` lines of live and ended journals,
the time `recency.log` holds for it, and, when none names it, its publication.
An owner **must** record a use when a lookup's result is served to the
build, including each action a whole-run record serves, when the action is reached
and served, and when it publishes, dated by the wall clock when it was
served; it **may** queue its uses and append their lines together, at the
end of its run, a key used more than once in the queue dated by its latest
use, so a run that dies before it appends loses its uses (an older recency,
an earlier eviction at worst); it **may** skip a use line for a key whose last use
line it wrote is less than an hour old by a monotonic clock read at the
append; and **must not**
append one for a hold alone, a rejected whole-run record, a borrow,
verification, listing, or a lookup served only by a digest record (whose
records are dated by their writes, build graph BGS5). A use line that cannot be written does not fail the
use. Eviction folds ended journals into `recency.log` before removing them.

Recency is an estimate that eviction orders by: a failed use line, or two
folds at once, one of whose rewrites loses the other's times, can make a
result look older than it is; a wall clock set back can make a use line
written before it look more recent than later ones. No rule's safety rests
on it.

**ST27: Lists dated by their lead.** A manifest list's recency **must** be the
later of its own write and its leading manifest's result's recency (ST26).

### 4.10 Layouts

**ST28: The layout lock.** Every process that opens layout `N` (writable or
read-only) **must** take a shared `flock` on `v<N>.lock` in the top directory
before it opens `v<N>/`, through a close-on-exec descriptor it keeps until it
closes the store. A writable opener creates the lock file when it is missing;
a read-only opener that finds none has no store. The lock file is never
removed. A collection of an older layout **must** take an exclusive
non-blocking `flock` on its lock file, then, holding it, decide again that the
layout is unused for long enough (build graph BGS10), and only then rename
the layout directory aside, to `.collecting-v<N>-<owner>-<n>`, `<n>` a
counter of the owner's that no other retirement uses, so no aside name is
ever used twice; it releases the lock after the rename, flushes the top
directory, and only then deletes the renamed tree. A layout whose lock it
cannot take is in use. An aside of a layout 8 or later is unreachable once
made, so any collector **may** delete it, by opening the aside without
following links, flushing the top directory after that open, and deleting
through the handle it opened.

**ST29: Versions.** A change to anything this specification states about the
on-disk protocol **must** take a new layout version (build graph BGS10).
A layout older than 8 has no layout lock, and no check can show that no
process of an older revision is about to use it. A revision that follows
this specification **must not** collect such a layout on its own; it
collects one only when a person asks (`ci cache prune-layouts`, build graph
BGS10), and the request states that no older revision runs on the machine,
or starts, from the request until the command ends: a maintenance interval
the person keeps. An aside whose rename back fails stays where it is, is
reported, and is deleted only by a later such request. A person who cannot
keep such an interval leaves those layouts alone.

_Rationale:_ an old opener that already holds handles into a layout set aside
keeps reading the aside, while the paths it hands a compiler resolve in a
`v<N>` another old process has recreated: a different generation, for as
long as it runs
(review 3, finding 12).
Only a person can know that no old revision runs.

### 4.11 Crashes

**ST30: Process death.** Killing any process at any instruction **must** leave
every generation complete or absent, every hold of a surviving owner intact,
and nothing a live process waits for: a dead owner's marks, holds and staging
entries stop counting the moment its lock is released (ST4): by its close's
unlock (ST34) or, for an owner killed before it closed, when the last
reference to its owner file's open file description goes, in any process's
descriptor table. A child forked without `exec` that outlives its killed
parent keeps that lock, and so the parent's holds, until it exits (ST36).

**ST31: Machine failure.** Before the publishing rename, the publisher **must**
flush every file and directory of the staging entry to stable storage, and
after it, the `results/` directory, so that after a power loss a generation is
complete or absent. On macOS a flush **must** be `F_FULLFSYNC`, since plain
`fsync` there does not reach the disk. Other changes are flushed before the
step that depends on them:

- a record file before the rename that replaces it, and its directory after
  that rename, before any step that relies on the new record (ST35, ST21);
- a condemnation, its directory and, when new, that directory's entry in
  `leases/` (ST23), so a known corruption is not served again after a reboot;
- `results/` and `trash/` after a move into `trash/`, before anything in the
  moved tree is deleted (ST20), and the top directory after a layout is set
  aside, before anything in it is deleted (ST28), so a reboot never finds a
  generation or a layout in place with some of its files deleted;
- the removal of a record, in `records/`, before the move it precedes (ST21),
  and every change of an explicit removal before it reports success (ST21);
- `results/` and `trash/` before any condemnation is removed (ST24, ST25);
- a `retiring/` entry before the change it announces, and `prune-token`
  before that entry is removed (ST21);
- every manifest list a prune rewrote, and `manifests/`, before it writes
  `pruned` (ST21).

A flush, in this specification, of a new or renamed entry includes its
directory, and of a directory the flushing process did not see durable, its
parent too, up to the first directory known to be durable. Every writable
opener of a layout, not only the one that created it, flushes `v<N>/`, each
of its fixed directories (§3) and the top directory once, before it relies on
them, and only then counts them as durable: an opener that raced the
creator cannot know the creator's flush finished. A `leases/<key>/`
directory is never assumed durable. The result of each
directory flush is checked on its own, apart from the rename's. A flush that
fails **must** stop the step that depends on it, which is reported. A later
flush that succeeds proves nothing about the data the failed one carried:
the kernel reports a lost write once, and may report success afterwards
without having written it. So a failed flush of a staged file or a new
record abandons that staging entry or file: the owner removes it itself, or,
for a publication, returns its outputs to the caller and reports failure
(ST9, build graph BGS2) and never publishes that entry, and the step starts
again only from bytes known good, written anew. A failed flush of a
directory, whose state on disk is then unknown, makes the owner stop making
durable changes for the rest of its life, reporting it: no publication,
digest record, condemnation, move, `retiring/` entry or token. This takes
precedence over every rule that would make one at an abort point (ST18's
ends, ST25's condemnation removal). It still tries what needs no flush:
removing its marks and lease files, withdrawing or keeping its holds, creating `eviction-due` again before it removes its
claim (ST10), and closing as ST34 says. Each of these is best effort: the
file system may refuse every metadata change from then on (A7), and the
owner then leaves what it could not remove, finishes waiting for its
operations in flight, and unlocks and closes its lock descriptor anyway
(ST34), so a forked child holding the same open file description does not
keep it alive. What it left is then a dead owner's, and each kind keeps
its own rule: its marks, lease files and claim on `eviction-due` stop
blocking anyone (ST4), and garbage collection reclaims them once the file
system accepts changes again (ST6, ST10); a `retiring/` entry still keeps
every prune from certifying or skipping until garbage collection has
replaced the token (ST21); and a condemnation still keeps every process
from serving its generation (ST24) until a collector removes it as ST24
allows. A condemnation names a generation, not its finder, so no reader
could tell a dead finder's from a live one's anyway.
The stop takes effect through one gate, by construction: the store holds
its layout only through gated handles, whose raw handle is private to the
one module that admits changes, so no code of the store can change the file
system without passing the admission. Each change is admitted immediately
before its primitive, one primitive at a time. A durable change is admitted
under the lock that setting the stop takes, and only while the owner has not
stopped, so a stop that has returned admits no later change from any thread;
a tree is removed one entry at a time, each entry admitted on its own, so a
stop takes effect between two entries. The admission holds no flush: a
file's data is written and flushed beforehand, in the owner's staging
directory, and only its rename is admitted as durable; a directory is
flushed after it. A failed flush between a change and the stop lets another
thread's change in that window: it was admitted before the stop, as a change
that began before the failed flush would be, and the failed flush has
already stopped the step that depended on it. No primitive and no
operation of a store starts while the calling thread is inside one of that
store's changes, the admitted primitives (a backend's callback that
reenters the store): it is refused before any I/O, so no stop is ever
raised from inside a primitive that then goes on. Inside one of its reads
nothing is refused: not reentering then is the caller's precondition,
below. A `Gate.stop()` called from inside one of its own
gate's primitives returns `deferred`: the primitive completes, and nothing
durable is admitted after it. The backends the store runs on make no
callbacks; only a test's fault hook runs code inside a primitive. The
refusal covers the store's changes, which are admitted; a hook inside one
of its reads (a listing, a stat) is not refused, and **must not** reenter
its own store either: a `close` reentered from inside its own read of
`ended/` would wait on itself
(review 22).
Such a hook may act out another store, a peer process in miniature, and that
store's operation then runs, flushes included, while the outer store's
gate lock is held. Two hooks on two threads, each acting on the other's
store, can wait for each other; no test does that, and none may: the
callback model admits a hook acting on another store only from one thread
at a time. Every
other change names its kind, one of the table below, as a type the
admission checks, narrowed to what the kind allows; a test reads this table
and the code's kinds and requires them equal, and checks that nothing
reaches around the gated handles.

| Exempt kind | The changes it covers, and why the stop does not hold them                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `open`      | the opener's: the layout's fixed directories, the owner file, the secret, the stamp and the ST32 probe; admitted only until the opener returns the store, which no caller can use before                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `close`     | the owner's own file, removed at close (ST34)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `private`   | the owner's own staging entries, the files it writes there before a durable rename, its own clock probe (`clock-probe-<owner>`), and the outputs sealed in its staging: no other owner reads them, and garbage collection reclaims a dead owner's. Which entries are the owner's staging is the store's own classification: the admission binds no name or directory to `private`, so naming it only on the owner's staging tree, its probe and the entries it stages is a precondition the store's code keeps, reviewed rather than checked; a handle that carries its directory's role, which would check it, is open (codex review 24) |
| `caller`    | the caller's own tree: its outputs moved into staging and given back (ST9), and the run link, a hand-off and no store change. The store refuses a caller's directory that is its layout or one of its fixed directories, by identity; that the directory lies outside the store altogether (not inside a generation, say) is the caller's precondition, which the store cannot check without walking up from it, and its handles never walk `..` (codex review 24)                                                                                                                                                                        |
| `signal`    | `eviction-due` and an evictor's claim on it (ST10), which a stopped owner still restores; a rename binds both its ends, a signal's name in the same directory, so it installs nothing elsewhere. That the directory is the layout's own top is the store's classification, as for `private`: a precondition its code keeps, reviewed rather than checked (codex and agy review 25)                                                                                                                                                                                                                                                        |
| `mark`      | the owner's marks (ST17), which a stopped owner still removes                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `lease`     | the owner's lease files (ST4), likewise                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `journal`   | journals and their move to `ended/` (ST26, ST6): no flush, and every owner is dead after a reboot; after the stop, only the owner's own (a name beginning with its owner name)                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `reclaim`   | garbage collection of a dead owner's marks, leases, staging trees, journals and owner file (ST6), none of them a change this rule forbids                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `flush`     | an open for writing that only flushes a file                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `fixed`     | opening a fixed directory of the layout (`walkAll`); after the stop it is opened, never made                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `layout`    | the layout's retirement (ST28, ST29), made by no owner on the caller's own top directory: a locked layout is set aside under its exclusive lock and its aside deleted after, a legacy layout without one only on a person's request, and the clock probe of either beside it                                                                                                                                                                                                                                                                                                                                                              |

Another process's later flush cannot see the error either; the fault model
assumes, as journalling file systems do on a failed metadata commit, that
the file system then refuses further metadata changes (A7). Journals, marks
and lease files need no flush: after a reboot every owner is dead.

These guarantees hold only on storage that honours a flush, and on a file
system configured to recover its metadata after a crash (A7): `ext4` with
its journal (the default; not one made or mounted without it), `xfs`,
`btrfs`, `zfs` and `apfs`. A device with a volatile write cache and barriers
disabled (`ext4` mounted `nobarrier`, for example), an `ext4` without a
journal, and a ZFS dataset with `sync=disabled`, which makes `fsync` a
no-op (D9), can lose or reorder flushed writes or split a rename; the store
does not detect any of them, and the person who configures the file system
keeps this precondition. On `tmpfs` a flush does nothing and the whole store is
lost at a reboot, which leaves every generation absent; A7 says nothing
about it. The fault model stops at the file system's own reports: a
file system that drops a corrupt directory block from a listing and returns
success (as `ext4` does, logging it only to the kernel) can hide a hold or
a record from every rule, and such damage is for `fsck`, not the store.

**ST35: Every record says it is whole.** Every file the store reads as a
record (result records, digest records, manifest lists, preimages, whole-run
records, `recency.log`) **must** end with a line `end <digest>`, where
`<digest>` is the store's BLAKE3 digest of every byte before that line, and a
reader **must** treat one whose last line is missing or whose digest does not
match as cut short (ST16), never as a shorter record. The `end` line is
checked before anything else in the file, its format version included, and
keeps its form in every format of a layout. Such files are written
to a new name in `staging/` (as `<name>-<owner>-<n>`, so ST6 reclaims a dead
owner's), flushed, and renamed over the old (ST31), so a crash leaves the
old file or the new.

A record's first line, and only it, names its format: a later `format`
line makes the record no record of that format, whatever it says. Lines
end at a line feed only, so a name recorded in a line (an output, a
manifest's file) may hold a carriage return but never a line feed: a
publication whose output name holds one publishes nothing, and a manifest
naming such a path is not kept. A whole-run record's payload is opaque: it
is framed by one line feed before its `end` line, which a reader removes,
so any payload reads back as written. The path digests in `digests/` are
not records in this sense: each is a cache entry that a reader checks
against the file's metadata and recomputes when it does not parse or does
not match, so a cut one costs a rehash, never a wrong answer
(review 17, codex finding 20).

### 4.12 File systems

**ST32: Share only what is safe.** Opening a writable store **must** check
that the top directory's file system is on an allowlist (Linux: `ext4`,
`xfs`, `btrfs`, `zfs` (OpenZFS 2.2 or later, D9), and `tmpfs` mounted with
`inode64` (A5) and never remounted without it; macOS: `apfs`), as
the kernel reports it, and that it
offers an exclusive `flock` that another open file description cannot take,
a no-replace rename, and a directory rename between `staging/` and
`results/`; a read-only opener checks the type and the mount rules below,
and needs none of the writing primitives. A `tmpfs` counts as mounted with
`inode64` only when its mount options name it. Linux prints `inode64`
whenever a `tmpfs` uses 64-bit inode numbers, whatever its build's default,
and hides both `inode64` and `inode32` only for a mount using 32-bit numbers
where 64-bit is not the default (`shmem_show_options`): a mount naming
neither is 32-bit, and is refused. Only the running mount's own options
count; no configuration file (`/proc/config.gz`, `/boot/config-<release>`)
upgrades one, as it may belong to another kernel. The refusal names what
was seen. The allowlist
is one list on every platform, since none reports another's types. Every process sharing a store
**must** see the whole top directory as one tree: nothing inside it, file or
directory, may be a separate mount. Every opener **must** check, on the
descriptor it opened, that each directory the protocol uses (`v<N>/` and
those in §3) and each protocol file it opens to lock or probe (`v<N>.lock`,
`owners/<owner>`) is on the top directory's device and is not the root of a
mount: on Linux by `statx` on that descriptor reporting
`STATX_ATTR_MOUNT_ROOT`, which also shows a bind mount of the same file
system (a kernel that does not report the attribute fails the check); on
macOS by `fstatfs` naming the top directory's mount point. It opens them by
descriptor from the top directory, refusing symbolic links. If a check fails
the store **must not** open, or, for an owner probe, the owner counts as
alive (ST4); the run continues without the store, reporting why. Files the
protocol only reads or lists (journals, marks) are not checked one by one;
that they share the one tree is the precondition above, which the person
running the containers keeps. Every property A1–A5 (§5) that a running
kernel can show **must** have a test against the real backend on each
allowlisted file system a supported platform runs on; such a test is
evidence for the kernels and mounts it ran on, not a proof for every one.
A2's byte-or-zero clause, which says what a live read overlapping an
append returns, is assumed of every allowed backend rather than shown by
such a test: a test can observe one race, never rule out the other bytes.
A6 and A7 are properties of the storage below the kernel, which crash
images on the fake file system (§6) assume and no test from inside the
kernel can show (review 18, codex on finding 24).

_Rationale:_ the protocol needs one kernel to see every process sharing the
store; no check from inside one kernel can prove that, but an allowlist of
local file systems excludes network, FUSE, `9p` and `virtiofs` mounts by
which a virtual machine shares a host directory. Containers on one host
share its kernel, and are supported when they share the whole top directory:
a container that mounted an empty directory over `v8/journals/` would
announce holds no collector outside it reads
(review 3, finding 3).
A mount placed over a directory after the store opened is not detected; the
descriptors the store opened at the start keep naming the directories it
checked. `overlayfs` is left off: a directory from a lower layer cannot be
renamed, and the upper directory seen from outside has other inodes.

## 5. The handshake

This section proves the property everything else rests on.

**Claim.** Let owner R hold key K (ST11) and use a generation it opened,
installed or handed out at step 3, until R releases the hold or dies. No
collector moves that generation from `results/<K>` between R's step 3 and the
end of R's hold, except a removal or replacement by R itself, which ST18
lets ignore R's holds once no acquisition of R on K is in flight.

Name the events. R: **H1** the announcement completes; **H2** the listing of
`leases/<K>/` that finds no mark; **H3** R opens or installs the generation.
H1 precedes H2 precedes H3. Collector C, in one collection of K (one mark
lifetime): **M1** the mark is created; **M2** the scan starts (its listings
are opened after M1); **M3** the rename into `trash/`; **M4** the mark is
removed. M1 precedes M2 precedes M3 precedes M4.

Suppose C's M3 moves the generation R uses. R observed that generation at
`results/<K>` during H3, so M3's rename took effect after that observation
(the calls may overlap; the proof uses only these points).

- **If M2 started after H1 completed:** R's journal existed when M2 listed
  `journals/` (it was created before H1 and is moved only by R's release,
  which by ST14 cannot run while the acquisition is in flight, and after
  it the hold has ended), its count of K stays above zero (a `D <K>` line is
  written only by an acquisition that has handed nothing out and closed what
  it opened, so R's acquisition, which uses the generation, writes none
  while it does, and each other acquisition's `D` cancels only its own
  `H`), and R is alive (its lock is held, so ST4 cannot judge it
  dead). M2 reads the journal
  after H1's write completed, so it sees the
  complete `H <K>` line (assumption A2). With a lease file, the file sits in
  the `leases/<K>/` directory C's mark is in, which cannot be removed while the
  file is in it, and C's listing of it sees the file. Either way C finds the
  hold and does not move: contradiction.
- **If M2 started before H1 completed:** M1 completed before M2 started,
  which was before H1 completed, which was before H2 started, so M1
  completed before H2 started (M1 itself may overlap H1). The mark exists
  from M1 until M4, and M4 starts after M3's rename took effect, which was
  after H3 observed the generation at `results/<K>`, which was after H2
  ended. So the mark existed for the whole of H2's
  listing, and the listing reports it (assumption A3). C is alive while it
  acts: it performs M3, and by ST34 an owner acts only while its owner file
  exists and its lock is held, so R does not judge the mark dead (A4), and R
  misses at H2: contradiction with R reaching H3.

So every collection either sees R's hold or ends before H3. A collection whose
M3 precedes H3 moved an earlier generation; R then opens a later one, or none.
Two collectors need no lock between them: the argument holds for each
collection separately. A publisher is a holder whose H3 is the install, so a
collection never moves a generation from under the process that published it
and still holds it.

**Cases the claim covers.**

- **Batches:** `holdAll` completes every line before any check, so each key's
  H1 precedes its H2.
- **A failed append:** a line not complete is no hold; the owner then falls
  back to a lease file or misses (ST11), and never reaches H3 without one.
  ST12 stops it writing that journal again, so a later line can never run
  into the incomplete one and turn into a line of unknown form.
- **Release:** after R moves its journals to `ended/` it no longer holds K,
  and ST14 makes that R's statement that its consumers are done. ST14 also
  keeps release out of every acquisition between H1 and its hand-off, so no
  acquisition reaches H3 on an announcement a release has already moved.
- **A withdrawal:** an acquisition that misses after H1 may write `D <K>`
  or remove its own lease file. It has handed nothing to a consumer and
  closed what it opened, so it uses no generation the claim must protect;
  every other acquisition's `H <K>` line, and every other lease file, still
  counts, since lease files are one per acquisition (ST11).
- **Condemnation:** condemners do not move (ST23); condemned generations move
  only by ST17, so the claim covers them.
- **One owner, two threads:** when C and R are one owner, the in-memory set
  is R's announcement and C reads it after M1 (ST13); R's check counts C's
  mark as a mark (ST11 step 2). Both cases of the argument then apply as for
  two owners, with the set in place of the journal. Only removal and
  replacement ignore their own owner's holds, on their caller's guarantee
  and with the owner's acquisitions of the key excluded (ST18); a
  replacement's own mark is ignored only by the hold of the key it
  publishes. Two collections in one owner have marks of their own and run
  one at a time per key (ST17), so neither removes the other's mark.
- **A replacement's publication:** its H1 precedes the replacement's scan,
  and its H2 ignores every mark (ST18). Let C be another collector whose M3
  moves the new generation. If C's M2 started after H1, the first case
  applies. Otherwise C's M2 started before H1 completed, so C's M1, which
  completed before its M2 began, completed before the replacement's scan
  began (H1 precedes that scan); M1 may overlap H1 itself. The
  replacement's listing of `leases/<K>/` comes in that scan; C's mark lasts until its M4, after its M3, after
  the install, so that listing reports it (A3), and the replacement skips
  without moving or installing anything: contradiction.
- **A condemnation after H2:** R already holds the generation and keeps using
  it; condemnation never moves it (ST23), so the claim still holds.
- **Closing:** by ST34 no thread of an owner acts after its owner file is
  removed, so no collection is in flight when others start judging it dead.
- **A forked child:** by ST36 a child forked without `exec` cannot act as
  its parent's owner, touches none of its inherited descriptors, and its
  inherited lock only keeps the parent alive.

**What the claim needs from outside the store.** Every process sharing the
store sees one tree (ST32); a consumer stops using a path before its owner
releases (ST14); and a caller that removes or replaces under its own holds
has no consumer left (ST18); and no child forked without `exec` waits on
the writeback of a descriptor it inherited (ST8); and nothing but the store closes or unlocks an
owner descriptor, in any process that shares the descriptor table it is in,
and, for a store value made in a process without a marker page, no forked process calls the
store before the store's fork handler has run in it, nor a descendant
whose epoch and process id both match its ancestor's; and every exclusion
ST36 lists, whatever the platform: no fork without handlers from inside a
store operation, nor a child that resumes a fiber parked inside one; no
fiber yields inside a store operation or a callback the store calls; no
process sharing its parent's memory calls the store before it runs another
program or exits; and no store is opened in a process that shares its
descriptor table (ST36). The proof cannot check these; they are the
callers' obligations, and the build graph's are in its BGS4 and BGS7.

**Assumptions.** The proof uses only these properties of the file systems
ST32 allows. ST32 requires a test against the real backend for each that
a running kernel can show; the rest are assumed, as each says:

- **A1:** a rename is atomic: every other process sees the old name or the new.
- **A2:** a read that starts after a write to the same file completed returns
  that write's bytes, on any descriptor of any process. A read that overlaps
  an append to a file returns, at each offset the append writes, either the
  byte it writes or zero, and below the old end of file the file's bytes
  as they were; it never returns other bytes. ST12 and ST13 rest on this:
  a torn line holds its own bytes and zeros, so it never takes a known
  form. Linux's page cache keeps the bytes past a file's end zero, so a
  read that sees a new size before the new bytes sees zeros there; this is
  assumed of every backend the store allows (ST32), not checked on each,
  and a backend that could expose other bytes **must not** hold journals.
- **A3:** a directory listing opened after an entry was created, and finished
  before it was removed, reports it, whatever other entries are created or
  removed meanwhile. POSIX leaves unspecified only whether a listing reports
  an entry added or removed after it was opened
  ([`readdir`](https://pubs.opengroup.org/onlinepubs/9799919799/functions/readdir.html)).
  The store's listing operation **must** guarantee this to its callers on
  every backend, and the in-memory file system used by the store's tests
  **must** model it, rather than ending a listing early when an entry is
  removed under it. The real-backend tests (ST32) list directories large
  enough to take several reads while other entries are created and removed.
- **A4:** a `flock` stays held until its open file description is unlocked or
  its last descriptor closed. The store unlocks or closes it only in close
  (ST34) or after a registration that failed (ST3: a failed rename, or an
  identity check that did not match), its descriptor is close-on-exec from its creation, and a forked
  child never unlocks or closes it (ST36), so the lock outlives its owner only in such
  a child, or in a descriptor table its owner shared, which ST36 forbids
  (both err towards "alive").
- **A5:** an open handle, of a directory or a file, keeps its device and
  inode for as long as it is open, so no other object can take that identity
  meanwhile. On `tmpfs` this needs 64-bit inode numbers: with 32-bit ones
  they wrap and repeat on a busy host, live files included. The kernel shows
  `inode64` in a `tmpfs` mount's options whenever it uses them, and an
  opener **must** check it (ST32). The check sees only the present: a
  `tmpfs` remounted with `inode32` and back may have wrapped meanwhile and
  can issue a live file's number again, so a `tmpfs` store needs one mounted
  with `inode64` and kept so for its life, a precondition of whoever
  configures it that the store cannot check.
- **A6** (for ST31 only): once a file or directory has been flushed, a later
  rename of it, and the flush of the directory it lands in, never reach the
  disk without it; and once a directory has been flushed, a later change to
  another directory never reaches the disk before it. This holds only on
  storage that honours a flush (ST31), which no test from inside the kernel
  establishes.
- **A7** (for ST31 only): after a crash, a rename of an object whose old
  name was durable is found done or not done, never half: the old name or
  the new names the object, not both and not neither. A1 is about running
  processes and does not give this; the file systems ST32 allows give it
  for their metadata when configured as ST31 requires (`ext4` only with its
  journal), and the crash model (§6) assumes it. On `tmpfs` nothing
  survives a crash, and A7 does not apply. A7 also takes a failed metadata
  flush to leave the file system refusing further metadata changes, as a
  journalling file system does when a commit fails and it aborts its
  journal, so no process, the store's others included, later sees a flush
  succeed over the lost change. A file system that carries on after losing
  a metadata write is outside the fault model, and so is a device that
  reports a failed cache flush (which `ext4`'s `fsync` can return without
  aborting its journal) and later reports success over the writes that
  flush lost; this is assumed, not tested.

The proof also assumes the file system reports what it cannot do: a
listing, read or flush that loses data without returning an error is
outside the fault model (ST31).

## 6. Verification

Every requirement below is falsified by a deterministic test that controls
the interleaving: a hook in the store at the named step, or a fake file system
(`MemVfs`) whose operations a test can pause and fail. A row of the table
below stays `planned` until every scenario in it has such a test; tests of
parts of many rows exist already, named `store.<rule>.*` in the store's
sources and listed with their milestones in the
layout-7 plan (`layout-7-plan.md`, beside the reviews). The
tests needed six things the file-system layer did not provide:
`flock`, the file system's type and mount-root checks as operations of every
backend; a model of the first two in `MemVfs`, including an owner's death,
which releases its locks, and a fork, which shares them; `MemVfs` listings
that satisfy A3; a crash model in `MemVfs`, from which a test builds the
image a reboot would find; fault injection in `MemVfs` (backends VFM9): a
failure scripted per call, with its error kind and errno, a short write,
and a flush that fails and loses the writes it carried for good, so a later
successful flush cannot make them durable; and, in the store, a seam that
sets the marker, fork epoch and process id a value sees, since `MemVfs`
models a fork's descriptors and locks, not its memory, handlers or process
id. Those come
first.

The crash model keeps every flushed change and lets a test keep some of the
unflushed ones, since real storage can persist an unflushed change early. An
operation is one change: a rename is kept whole or not at all (A7), and an
unflushed write, each on its own byte range, may be kept whole, dropped, cut
short or extended with zeros, independently of every other write,
as a crash can leave file data. The images a test builds at a cut are those
keeping every subset of at most two unflushed changes, and, for each change
a flush depends on, the image that keeps everything up to it and nothing
after; enumerating every subset is exponential and is not attempted.

Each test's oracle names the operation, its owner and the generation ids
involved, so an exception a rule allows (ST18's own holds, a condemnation
after H2) is not reported as a violation, and a forbidden outcome is not
excused as one.

| Rule | Falsifying scenario                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | Status  |
| ---- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------- |
| ST1  | `putBlob("#payload")`, a key with a line break, upper case or `.`, through every entry point (hold, batch hold, lookup, publish, remove, blob): rejected, nothing created; a valid key held, then evicted by another owner: skipped                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | planned |
| ST2  | two owners opened in one process get different names; a forced name collision picks another                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST3  | pause registration between create and lock: a probing collector does not see `owners/<owner>`; garbage collection removes `.new-<owner>` before the lock: registration retries under a new name; that, with a second opener forced to draw the same name and create `.new-<owner>` again before the first locks: the first's check finds another file at `owners/<owner>`, and it starts over without removing anything; a rename failing every time: the open reports the error after a few attempts; no mark exists before the check; the owner descriptor is close-on-exec from its open                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST4  | an owner in a child process killed: judged dead; alive while it runs; a second store in the same process judges the first alive; unreadable owner file: alive                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | planned |
| ST5  | an owner killed, garbage collected, and a new owner opened: the dead owner's leftover mark and lease file still count as dead; a name seen only as `.new-<owner>` is not remembered as dead                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST6  | garbage collection with a live and a dead owner: only the dead one's files go; a publisher killed right after making its staged directories read-only: garbage collection removes the staging entry                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | planned |
| ST7  | an empty directory at `results/<key>`: install fails, directory untouched; a backend without no-replace: store does not open; two publications of one key carry different generation ids                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | planned |
| ST8  | an output with two links: not published, outputs serve the run; a published file is mode `0444` and a directory beneath `results/<key>/` is `0555`, and deletion from `trash/` still empties it; a failed publication returns its outputs with writable directories; an action that leaves a child writing its output after it exits: the build graph's documented precondition is broken, and a sampled rehash of the result reports `corrupt`; a staged file whose flush fails: the outputs return and the action fails; the publisher's hash reads and its flush of each file go through one open file description, open between them (the fake records the description each read and flush uses); another process waiting on the file's writeback through an independent description after the publisher opened its own: the publisher's flush still reports an error injected after its open; on the real backend, a second thread waiting through the publisher's own description consumes an injected error: the documented precondition is broken, and the publication's flush reports success over the lost write                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | planned |
| ST9  | the run's link fails after install: publication reports failure; outputs cannot be returned after a failed install: the action fails                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | planned |
| ST10 | an eviction claims and ends between a publisher's two marker writes: `eviction-due` exists afterwards; a dead owner's claim becomes `eviction-due`; a condemnation creates it; an eviction that skips a held condemned generation leaves it                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST11 | lookup paused after the announcement: a collector skips the key; paused before it with a mark in place: the lookup misses; a missing `leases/<key>/` is no mark; a lookup that opens a generation, finds it condemned and misses writes `D <key>`, and another acquisition's hold of the key in the same journal still counts; two acquisitions of one owner falling back to lease files for one key, one handing out its path and the other missing on a collector's mark while that collector is paused between mark and scan: the collector finds the remaining lease file and skips; a lookup that finds a condemnation of the current generation before announcing writes nothing, and one that finds a stale condemnation announces as usual                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      | planned |
| ST12 | a short append, space restored, then another hold: a collector still sees the later hold (it is in a new journal); a journal with a malformed complete first line: every key held; an empty journal and one with its header cut short (a header append failing with `ENOSPC`): nothing held, nothing cached, and a full-disk eviction proceeds; a journal with an incomplete last line, `H K`, `H K`, `D K`: K held; one with a complete line of an unknown form (a second header, or a torn read through a fault hook that returns a line with stale bytes): every key held on that reading, and the parse cache stops before it, so the next reading, which sees the whole line, counts K                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST13 | a journal unreadable: the key counts as held; a collector caches a parse, the owner appends `H <key>` to the same journal and completes its check, then the collector's marked scan sees the hold; a cached parse is not reused for a released journal's successor; two threads of one owner, one acquiring and one collecting the same key, under every interleaving of the addition, the mark, the reading and the check: at least one sees the other; two acquisitions of one key in one owner, one withdrawing, and a collecting thread: the remaining hold is counted                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | planned |
| ST14 | journal creation fails at rotation: the next hold uses a lease file or misses; a run cancelled with batch acquisitions never reached: close abandons them and does not wait forever; a lookup paused after H1 (journal and lease-file forms) while another thread of the owner releases: the release waits, and no path is handed out unprotected                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | planned |
| ST15 | evict and republish between a borrow's record read and output read: the borrow misses; a borrow of a condemned generation paused between its condemnation listing and its identity check while a collector moves it and removes the condemnation: the borrow misses; explain's second read of a producer rejects a changed record                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | planned |
| ST16 | a held entry under another owner's mark: `busy`, `readBlob` not `corrupt`; a moved entry: `absent`; a missing output in place: `corrupt`; a FIFO and a file at `results/<key>`: `corrupt` without blocking; `EIO` on the record: `unreadable`; each with an older digest record present, which serves only the `absent` case; a FIFO replaced by a valid directory between the two opens: the lookup starts again and hits; a valid future-format record: `other`; a supported record with only its version digit changed: cut short, so `corrupt` in place; a caller whose leading manifest changes between its lookup and its use of a digest record: no record of a key it did not look up is served; an evictor that writes the digest record of a published generation and dies before moving it, with a lookup that saw the key absent before the publication: the record is not served; a success record naming an output the action does not declare, or lacking one it does: not served, from the published generation and, after its eviction, from its digest record (build graph BGS6); a tree output: a populated declared tree and an empty one served, a missing declared tree not served, a file outside every declaration not served, each from the published generation and from its digest record; the same trees, one with an empty directory nested in it, through a sampled whole-run hit (BGS12) and verification: each passes, its directories opened as directories; a same-size change to an output then an eviction that did not sample it: the digest record names the published digest; a successful generator whose outputs are intact and whose `diagnostics` changed by one byte, through an ordinary lookup, a whole-run hit and an eviction: none serves or copies the damaged diagnostics; two productions of a declared tree that differ only by an empty directory: their outputs digests differ, and so does the key of a consumer that reads the tree; a tree of empty directories `a` and `b` and a tree of one empty directory named `a`, a line break, then `D b`: their outputs digests differ, and so do the encodings of two empty directories `2` and `xxxxxxxxx` and of one named `1D9xxxxxxxxx`; the test vector above encodes as given | planned |
| ST17 | the exploration below; an eviction whose rename fails with `EXDEV`: the key is skipped and reported; two collections of one key by one owner: the second waits, and neither removes the other's mark; two collectors of different owners that see each other's marks both skip, and `eviction-due` exists afterwards                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | planned |
| ST18 | evict a key the evicting owner holds: skipped; one owner's evictor thread and lookup thread in every order of their steps: no held generation moves; a replacement while its own owner's lookup of the key has opened the generation but not handed it out: the replacement waits; a hand-off after the caller's word and before the removal begins, with no wait: the removal skips the key; a removal given no word: its owner's holds count; a replacement from a freshly opened store runs through mark, exclusion, its announcement (complete before its scan opens `journals/`), scan, `retiring/` entry, settlement, move, check, install, hand-off, unmark and token, in that order; a replacement of a key whose result was evicted moves nothing and installs; a replacement of a condemned generation removes the condemnation before its unmark; a replacement whose hand-off fails after its install keeps its hold and reports failure; another owner's evictor marks the key between the replacement's move and its install: the install still succeeds, and that evictor, its journal read before or after the replacement's announcement, never moves the new generation while its consumer runs; an evictor that marked before the replacement's scan: the replacement skips and withdraws its hold; a replacement whose check fails after its move, and one whose install rename fails: its mark is removed, it reports that nothing took the old generation's place, the token is replaced, and another owner then publishes the key; a replacement over an `other` generation: it moves and installs; one whose inspection is `inconclusive`: nothing moves, its hold is withdrawn and the token replaced; one whose token replacement fails after the hand-off: it reports the new generation published, keeps its hold, reports the failure apart, and its `retiring/` entry stays, so prunes neither certify nor skip until garbage collection replaces the token after its death; a removal by one thread while another thread's lookup of the same key is between its announcement and its hand-off: the lookup hands its result out while the removal waits, and the removal skips the key                                                                   | planned |
| ST19 | removal by task paused after selection while the key is republished with another record: the new generation stays; eviction paused likewise: the new generation stays, or, if chosen again by its own record, the digest record written is the new one's; eviction of a condemned or recordless generation, or of one whose record is well formed but names a missing output: no digest record written, the older one removed; an `EIO` under the mark: left in place and reported; an unknown format: an eviction over the bound moves it without a digest record, a removal by task leaves it; `results/<key>` missing under the mark: `absent`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | planned |
| ST20 | no code path renames out of `trash/` (the exploration asserts it); a crash image taken after a move into `trash/` and a deletion inside it: `results/<key>` is complete or absent                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | planned |
| ST21 | the digest record write fails: the result stays and is reported; the removal of a stale `records/<key>` fails: the result stays; an older digest record and a condemned generation retired by removal, by garbage collection, and by a replacement whose install then fails: the next lookup of the key is not served by the digest record; a full-disk eviction whose record write fails: the result moves without one; a removal by toolchain of a key that has only a digest record: the record goes, and the next lookup misses; a prune whose scan overlaps a retirement: no later skip hides a manifest left droppable, outside ST21's accepted exceptions (§6's prune oracle); a prune that read the token a retirement had already written, and finds `retiring/` empty after the retirement removed its entry: certifies, and the next prune may skip; a records-bound removal killed after its change and before its token, with nothing changing afterwards: prunes keep running until garbage collection replaces the token, then one scans again; the same cut by a crash: likewise after the reboot; a successful removal of a record-only key, then power lost at once: the record is gone after the reboot; a toolchain removal listing `records/` while an eviction moves a matching key from `results/` to `records/`: the key is removed; the same eviction finishing after the removal's `records/` listing: the remover finds the record under its mark and removes it; a key skipped for another owner's mark: reported, and the removal does not report success; a key another remover unlinked before dying unflushed, found absent by a second removal: that removal flushes `records/` before success, and after a power loss the record stays gone; a removal whose listing of `records/` fails: no success; a prune that removed an emptied list, cut after its certificate: the list is gone after the reboot too; a retirement that runs whole between a prune's last token read and its certificate write: the certificate names the old token, and the next prune scans; the same interleaving with a skipper that saw `retiring/` empty and read the old token before the retirement: it reads `pruned` first and the token last, and does not skip    | planned |
| ST22 | `removeTree` fails during a reclaim: the report does not count its bytes                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | planned |
| ST23 | a sampled rehash finds a mismatch while another owner holds the key: the generation stays, the condemnation exists and is flushed; a generation with no record: `.condemned-unidentified`; a record failing with `EIO`: not condemned; the condemnation's creation fails: the finder does not serve the generation and reports it; a condemnation in a `leases/<key>/` another owner created unflushed, then power lost: the crash image keeps it; a lookup that found corruption writes its `D` line only after its condemnation is flushed; `EIO` injected at the condemnation's directory flush: reported, the file stays, the finder serves nothing; `ENOSPC` at its creation: reported, nothing created; a sampled mismatch whose condemnation fails with `ENOSPC`: when its action is reached, that generation is not served and the action runs, though an unsampled lookup elsewhere could serve it; an `unreadable` verdict: the reached action reads the generation anew (build graph BGS12); a mismatch whose condemnation fails, then a second run, and a second store value, in the same process on the same layout: each refuses that generation; the same process losing a publication to it: its adoption refuses it; a mismatch whose condemnation fails with `ENOSPC`, then another process that evicts the generation and writes its digest record, then a second run of the finder: the record names the refused generation, and the finder's lookup does not serve it; an install never flushed, an eviction that writes and flushes a digest record and dies before moving, then a condemnation of the generation and a power loss: the install survives (the eviction flushed `results/` first), the generation is found condemned, and the record serves nothing; a read-only digest lookup in one thread that pins the record before a second thread refuses its source generation, the evictor moving that generation afterwards: the first thread's lookup does not serve it                                                                                                                                                                                                                                                                                 | planned |
| ST24 | after condemnation: a lookup, a borrow, a whole-run record and a losing publisher's adoption all treat it as `corrupt`; a condemnation of an id no generation has: ignored; a condemnation present when a borrow's step 4 lists `leases/<key>/`, whenever it was made: the borrow misses; one made after that listing: the borrow may succeed; a writable process that finds corruption without a hold: condemns nothing; a condemned generation whose record format this build does not know: reported `other`, not served                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST25 | a condemned key no one holds: the next eviction moves it first, removes the condemnation before its mark, and a new publication succeeds; a collector killed between the move and removing the condemnation: the stale condemnation blocks nothing; a stale `.condemned-unidentified` and a new generation whose record reads `EIO`: the new generation is `unreadable`, not condemned; a crash image cut after the condemnation's removal never has the generation back at `results/<key>` without it; a collector killed after moving a condemned generation and before its flushes, a second collector that finds the condemnation stale, then a crash: the image never has the generation in place without its condemnation; a collector that moved a condemned generation: its inspection reports `absent` and it removes the condemnation; an older build that reads a newer, condemned generation as `other`: it keeps the condemnation                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          | planned |
| ST26 | a key held early in a long run but used once late: dated by the use; a key used twice two hours apart: dated by the second; a wall clock stepped back an hour between two uses more than an hour apart by the monotonic clock, each appended as it is served: the second is still written; two such uses queued in one run and appended at its end: one line, dated by the later wall time (ST26 permits the queue); a rejected whole-run record, and a speculative link removed before its action ran, leave recency unchanged                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | planned |
| ST27 | a list whose lead was used yesterday and written last week: dated yesterday                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | planned |
| ST28 | an opener paused between the lock and opening `v<N>/`: a newer revision's collection does not take the layout; a run that uses the layout between a collection's first age check and its lock: the collection's check under the lock keeps it; a read-only opener creates no lock file; a power loss while a set-aside layout is being deleted: the layout is in place whole or gone; a helping cleaner paused after its flush while the layout is retired, recreated and retired again by the same owner: the second retirement has another aside name, and the cleaner deletes only the tree it opened                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | planned |
| ST29 | a run that has not been asked: no layout before 8 is collected; the command names the maintenance interval it needs before it starts; an asked collection whose rename back fails: the aside stays and is reported, not deleted                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | planned |
| ST30 | a publisher, a collector, a condemner and a releasing owner killed at each step: every generation complete or absent, every surviving owner's holds intact, the dead owner's marks ignored by the next lookup                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | planned |
| ST31 | crash images from the fake file system cut after every operation of publication, record replacement, condemnation, collection and layout retirement, each keeping every flushed change and the unflushed ones the crash model chooses (every subset of at most two, and each dependency prefix), with unflushed writes kept, dropped, cut or zero-extended: every generation complete or absent, no stale digest record, no record read as whole when cut, no condemned and flushed generation in place without its condemnation; a flush that fails stops its step; a staged file whose flush fails once and then succeeds without writing the lost data: the stage is abandoned, never published; a directory flush that fails mid-eviction, the fake then accepting changes again: the owner makes no further durable change, but removes its mark, puts `eviction-due` back and closes, and another owner then looks the key up and evicts; the same failure, the fake then refusing every metadata change from every owner: the owner closes its lock descriptor anyway, and once the fake accepts changes again garbage collection reclaims its mark, its claim and its `retiring/` entry; on macOS, `F_FULLFSYNC`; the cost measured against D3 on `ext4`, `btrfs` and `apfs`; a replacement whose flush of `results/` fails after it moved a condemned generation and before its install: no token is written, its `retiring/` entry and the condemnation stay, and garbage collection settles both after its close; an owner with a forked child holding its open file description, whose directory flush fails under a refusing fake: its close unlocks, a probe finds it dead, and garbage collection reclaims what it left once the fake accepts changes; a condemnation already flushed, then a failed flush of an unrelated directory and the owner's close: a borrow by another process before any collection refuses the generation, and a `retiring/` entry the owner left keeps a prune from skipping until garbage collection replaces the token                                                                                                                                                                                                                     | planned |
| ST32 | a fake file system refusing `flock`, or reporting a type off the allowlist, or a mount root at `v8/journals/`, or a file bind-mounted over `v8.lock`: the store does not open, read-only included; one refusing only no-replace rename: a writable opener does not open, a read-only one does; a file bind-mounted over `owners/<owner>`: the probe counts the owner alive; the real backend reports each allowlisted type correctly, and A1–A5 hold there, with A3 tested on listings of several reads under churn; a `tmpfs` without `inode64`: does not open (a remount history that wrapped is the configurer's precondition, not tested); a `tmpfs` mount option is read on the real backend; the file-system identity query (VFB11) reports a `tmpfs`'s `inode64` only from its mount options; ZFS (D9) opens, and the real-backend tests of A1–A5 run on it                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      | planned |
| ST33 | `leases/<key>/` removed between a creator's directory creation and its file creation, or removed and made again so the creator's handle names a removed directory: the creator retries and its entry is in the directory `leases/<key>` names                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | planned |
| ST34 | close while a collection and a publication are in flight: close waits for both before removing the owner file; a close with a forked child holding the owner descriptor: the close unlocks, and the owner is dead though the child lives                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | planned |
| ST35 | a record, manifest list, digest record, preimage, whole-run record and `recency.log` each cut before `end`, and each with a byte changed inside: read as cut short                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      | planned |
| ST36 | a child forked without `exec` calls a store operation: it fails, nothing changes; the child destroys the inherited store: the parent's owner file, descriptor and lock stay, and the parent still holds its keys, for a `fork` and, separately, for a `clone` with `CLONE_FILES` (on the real backend: the fake copies descriptor tables); a child that does nothing outlives its killed parent: the parent counts as alive until the child exits; a child in a new PID namespace: still refused, by the fork epoch; a child made by `clone` without fork handlers: refused, by its process id; its refusal set started afresh by the whole fork identity, a same-pid child included, and made ready before any thread uses it; a fork from a signal handler during a marked collection, the parent finishing and another owner publishing before the child resumes: the child ends at once and moves nothing; no test of a fiber parked inside a store operation: ST36 forbids it (no fiber yields inside an operation, codex review 19, finding 18); the store's fork handler is registered before `main`; handler order and a new PID namespace are tested on the real backend, an injected epoch and process id covering the check alone; a fork without handlers (a raw `clone`): the epoch stays, the marker changes, the inherited value refuses; a descendant that asks for its identity leaves the page it inherited zero and gets a marker at another address (no random draw, so no equal draw or repeated clock reading can bring the old one back); an injected identity with equal epoch and process id and another marker (the three-process lineage of two forks without handlers): refused; on a platform without wipe-on-fork, that lineage is the documented exclusion                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | planned |

The handshake proof (§5) is also checked by a bounded exploration on the fake
file system, over the file operations of: two lookups (one in the same owner
as a collector), a publisher, two collectors (one evicting, one replacing), a
condemner, an owner that releases and rotates its journal, an owner that dies
and the garbage collection that reclaims it, a borrow, a pruner, a
manifest-list writer, and an append that
fails. Every interleaving of four participants is far too many (four of ten
operations each have about 10²¹), so the exploration bounds preemptions: each
run of a chosen set of participants explores every schedule with at most two
switches between participants away from where one would block, which finds
the races of §5 that need one or two. It explores only one order of two
operations that commute: their results, their effects on names, and the
flushes their durability depends on are the same in either order. Two
operations on different entries of different directories need not commute:
both can compete for the last free space, or one can be ordered behind a
flush of the other's directory. Races that need more switches are run as
directed schedules: a collector reading a replacement's journal before its
announcement and listing `leases/<key>/` after its mark is gone (three
switches, review 6, finding 1),
and a collector dying between a move and its flushes while a second removes
the stale condemnation, then a crash
(finding 3);
each finding of a review that needs more switches than the bound joins
them. It asserts, per operation:

- no generation a live hold protects moves, except by a removal or
  replacement of the holding owner with none of its other acquisitions of
  the key in flight and none of its consumers of the generation still running
  (the oracle tracks handed-out paths until their consumers end);
- no lookup or borrow returns bytes of two generations, or of a generation
  that a condemnation named when the borrow's condemnation listing or the
  lookup's check read `leases/<key>/`;
- no lookup that finds the key `absent` is served by the digest record of a
  generation that was removed, replaced or condemned, or by another key's
  record;
- for every change that ended, or whose owner was reclaimed, before the
  skipping prune opened the token it compared (T6's observation point), no
  prune skips on a certificate whose scan missed a manifest left without a result
  or digest record, except one a manifest-list write put back, or one kept
  because the prune saw a generation a crash then lost (ST21);
- a dead owner's marks and holds block nothing once it is judged dead;
- nothing leaves `trash/`.

At each operation of a publication, a condemnation and a collection, it also
cuts a crash image (above) and asserts that every generation in it is
complete or absent, no stale digest record serves its key, no cut record
reads as whole, and no generation that was condemned and flushed is in place
without its condemnation. The exploration is bounded, and it is evidence,
not a proof; longer histories are left to §5.

## 7. Decisions

**D1: Liveness by `flock`, not process ids.** Process ids are reused, are
meaningless across PID namespaces, and were judged without the namespace when
`/proc` was unreadable. `flock` locks belong to an open file description, so
two stores in one process do not share them (unlike `fcntl` record locks),
they work across PID namespaces on one kernel, and the kernel drops them when
the last descriptor of the description closes: when the process dies, unless
a child it forked without `exec` still holds a copy (ST36). The cost is one descriptor per open store. Nix judges its
temporary roots the same way (`nix-family.md`). Revisit if the store must
support a file system without `flock`.

**D2: Condemn in place instead of moving corrupt results.** Moving a held
corrupt generation revokes paths a compiler is reading
(review 1, finding 3).
Condemnation leaves it in place until the holds end. It also makes repair
idempotent, which removes the repair lock and its dead-lock takeover, whose
read-then-rename let two repairers in (finding 2). A condemnation names a
generation by the random id in its record, not by device and inode: those can
be reused after a deletion and can change across a reboot, while a
condemnation outlives both. The cost: a corrupt key stays unpublishable until
its holders release it.

**D3: Durable publication.** A store that loses a result after a power loss
costs a rebuild, but one that keeps a truncated result serves it until a
sampled rehash finds it. Flushing the staged files before the rename gives the
simple contract of ST31. Revisit if measurement shows the flushes cost more
than 5 % of a cold build's wall time on `ext4`, `btrfs` or `apfs` (where
`F_FULLFSYNC` is much slower than `fsync`); the alternative is to verify
entries published shortly before an unclean shutdown.

**D4: Uses are journal lines with times.** Recording use by touching the
published directory would change metadata that whole-run records check, and
dating by a journal's modification time dated an early use at the journal's
last write. A timed line in the journal the owner already writes costs one
append per served key.

**D5: No hold expires by age.** A paused build that resumes after a day still
uses its paths; age cannot prove a hold ended. A hold ends with its release or
its owner's death. A hung owner keeps its holds; `ci cache stats` names it.

**D6: No hold without write access.** A read-only consumer borrows. No
consumer needs to keep a result alive without being able to write its own
journal; a shared lock per key for read-only holders is left out until one
does. A read-only blob read (`readBlob`) is a borrow: it verifies the blob's
digest on the bytes it borrowed.

**D7: Withdraw a missed hold with a line, not a rewrite.** A lookup that
announced a key and then missed (a mark, a condemnation) used to leave its
hold until the run ended, and overlapping runs that kept missing a condemned
key could keep it from ever being collected
(review 3, finding 11).
Journals stay append-only: a `D <key>` line cancels one `H <key>` line, and
holds are counted, so one acquisition's withdrawal never cancels another's.
A withdrawal that cannot be written errs towards holding.

**D8: Older layouts are collected only on request.** A layout without a lock
file cannot tell a collector that an older revision is about to open it, and
a collection that races such an opener can leave it reading one copy while
its compilers read another (ST29). Automatic collection of those layouts is
dropped; `ci cache prune-layouts` collects them when a person states that no
older revision runs. Layouts from 8 on are collected automatically under
their lock (ST28). The cost: disk space held by old layouts until someone
prunes them, which `ci cache stats` reports.

**D9: ZFS is on the allowlist.** The owner's decision (2026-12-06),
following from the earlier approval of local file systems only, ZFS
(OpenZFS on Linux) being one; the machines the store is developed on keep `$HOME`, `/tmp` and the
cache on it, so leaving it off would leave them without a store. It is
admitted from OpenZFS 2.2, the first release with `renameat2`'s
`RENAME_NOREPLACE`, under ST32's conditions: the writable opener's probes
check the no-replace rename and the exclusive `flock` at every open, and
A1–A5 are tested on the real backend, on ZFS, where the development
machines run them. A6 and A7 are assumed, as for every other file system:
OpenZFS's transaction groups and intent log honour `fsync`. One ZFS
setting breaks A6 outright: a dataset with `sync=disabled` makes `fsync` a
no-op. The store does not read the property (it would need the `zfs` tool
or an ioctl of its own); it is the configurer's precondition, stated with
A6 (§5).

## 8. Open questions

1. **Windows.** The store has a Windows file-system backend, but this
   protocol specifies no Windows behaviour, and ST32's allowlist names no
   Windows file system, so a Windows store does not share. Should it get a
   protocol of its own? Owner: the store.
2. **The cost of ST31.** D3's threshold needs a measurement before
   implementation of ST31 is accepted.
3. **More file systems.** `overlayfs`, `zfs` and `f2fs` are off ST32's
   allowlist until A1–A5 and no-replace rename are tested on each, A6 and A7
   are established for it, and, for
   `overlayfs`, the lower-layer rename failure is handled. Owner: the store;
   decided when a user needs one.
4. **Writers an action leaves behind.** ST8 rests on the build graph's
   actions leaving no descendant that can write their outputs. On Linux a
   subreaper or a cgroup per action could detect a descendant that outlives
   its action and refuse to publish; whether the cost is worth it is open.
   Owner: the build graph.
5. **A writeback error forgotten with its inode.** ST8 accepts that the
   kernel forgets an unseen writeback error when it evicts the inode before
   the publisher hashes the file, and the result then holds what the disk
   held. Two checks would close it: each action flushing its outputs before
   it closes them, or a file-system error fence over the publications
   pending (`syncfs`, on Linux 5.8 and later, through a descriptor opened
   before the actions, reporting any writeback error since; one call can
   cover a batch of publications). Is either worth its cost, measured as D3
   measures ST31? Owner: the store, with the build graph for the first.

## Grounding

The research behind this specification is in
`docs/research/store-concurrency/grounding/`: a brief, four reports on fifteen
systems, and the reviews of this specification with the verification of each
finding and the response to it. Every claim in the reports cites code at these
commits, cloned under `/home/zlx/code/repos`:

| Family      | Project                     | Local clone         | Commit         | Report              |
| ----------- | --------------------------- | ------------------- | -------------- | ------------------- |
| Nix         | Nix                         | `nix/nix`           | `06a0bfb7e76c` | `nix-family.md`     |
| Nix         | Lix                         | `cpp/lix`           | `011a292bda9a` | `nix-family.md`     |
| Nix         | Guix daemon                 | `scheme/guix`       | `bbf254bacccd` | `nix-family.md`     |
| Nix         | Snix                        | `snix/snix`         | `c27950ab360b` | `nix-family.md`     |
| Containers  | containerd                  | `go/containerd`     | `ad49daafe188` | `containers.md`     |
| Containers  | containers/storage (Podman) | `go/container-libs` | `3679c607fdb1` | `containers.md`     |
| Containers  | OCI distribution (registry) | `go/distribution`   | `d4e4039de91c` | `containers.md`     |
| Containers  | moby                        | `go/moby`           | `a737a843be77` | `containers.md`     |
| Build tools | Bazel                       | `java/bazel`        | `e36c0dfdb4f1` | `build-tools.md`    |
| Build tools | Buck2                       | `rust/buck2`        | `9b15b7af32d4` | `build-tools.md`    |
| Build tools | Cargo                       | `rust/cargo`        | `e7155031f4a7` | `build-tools.md`    |
| Build tools | ccache                      | `cpp/ccache`        | `43bff5101ad4` | `build-tools.md`    |
| Build tools | sccache                     | `rust/sccache`      | `27ecce85e2f5` | `build-tools.md`    |
| Build tools | Turborepo                   | `rust/turborepo`    | `4e3bdf1eff82` | `build-tools.md`    |
| Git         | Git                         | `c/git`             | `566b6997dd47` | `git-and-theory.md` |

Theory, in `git-and-theory.md`: hazard pointers, epoch-based reclamation,
read-copy-update, Pony's reference capabilities, Rust's ownership, Capsicum
and WASI capability handles, and the POSIX and Linux guarantees for `write`,
`rename`, `readdir` and NFS caching. Paper citations there are from memory and
marked so.
