# The store's correctness through three views

An argument that the
[store memory model](../../../specs/store/memory-model.md) (as revised in
answer to the reviews through review 16) is safe. The argument reads the model three ways: as
shared-memory reclamation with hazard pointers, as a database, and in its own
terms. Each outside view brings principles that its field has already proved.
This document checks which of them the store's rules satisfy, states the
store's invariants in its own terms, and proves the safety properties of the
contract from those invariants. It also lists the obligations the proofs
cannot discharge, and what the two outside views showed missing.

The proofs are by hand, over the model as specified. They do not show that an
implementation follows the model; §6 of the specification and its
falsification tests are for that.

## 1. The system the proofs reason about

**Agents.** Processes on one machine share one directory tree on a local file
system. Each writable open store is an **owner**, and an owner may run
several threads. Read-only stores borrow and own nothing.

**Calls.** Calls that conflict on one directory entry (a create, a rename, a
removal of one name) take effect in an order consistent with real time. Not
every call is one atomic step: a read can overlap an append and return part
of it (A2 says what it can return), and a listing that spans several
`getdents` batches is no snapshot (A3 gives it a continuous-presence
guarantee instead). The specification's assumptions A1–A3 and A5 state
exactly what the proofs use. On
Linux they come from the kernel's own locking:

- a create takes the parent directory's `i_rwsem` exclusively (an `O_CREAT`
  open: `fs/namei.c:3295` at `7d2a07b76933`);
- a listing's `getdents` takes the same lock, shared or exclusive
  (`iterate_dir`, `fs/readdir.c:54–57`).

So a listing batch and a create in the same directory never overlap. Calls
in general can overlap, though, so each call is an interval from its start
to its return. Write `a ≺ b` when call `a` returned before call `b` began.
Two calls of which neither precedes the other overlap, and a proof may use
for them only what A2 and A3 say about overlapping calls. The proofs below
chain `≺` through the gaps: if `a ≺ b`, `b` starts before `c` returns, and
`c ≺ d`, then `a ≺ d`.

**Failures.**

- A process may stop at any instruction (crash-stop). A dead owner's name is
  never used again (ST2, ST5).
- The machine may lose power. What then survives is governed by A6 and A7
  and by the flushes of ST31.
- Storage may report an error. A failed directory flush makes its owner stop
  making durable changes, and A7 takes the file system itself to refuse
  further metadata changes (ST31).

**Safety properties.** These restate the contract at the head of the
specification:

| #   | Property                                                                                                                                       | Contract item |
| --- | ---------------------------------------------------------------------------------------------------------------------------------------------- | ------------- |
| S1  | No collector moves a generation from under a live owner whose hold passed its check, except an own removal or replacement under ST18           | 2             |
| S2  | A published generation's bytes never change                                                                                                    | 1             |
| S3  | A borrow, and a holder's consumer while its owner lives, read the bytes of one published generation or miss, never a mix                       | 4             |
| S4  | A condemned generation is served to no reader that checks after the condemnation exists                                                        | 5             |
| S5  | A digest record serves a key only at an instant the key had no generation, and only from a valid, marked inspection of the generation it names | (BGS5, ST16)  |
| S6  | Once a change that can make a manifest droppable has replaced the token, no prune skips on a certificate whose scan began before that change   | (ST21)        |
| S7  | After a power loss, every published generation is complete or absent, and no removal that reported success comes undone                        | 7             |
| S8  | No process judges a live owner dead                                                                                                            | 3             |

Recency (ST26) is an estimate, and no safety property depends on it.

## 2. One dictionary for three views

| The store (our terms)                          | Hazard pointers and lock-free structures                       | Databases                                                                            |
| ---------------------------------------------- | -------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| generation (immutable, with a generation id)   | a node, immutable once published                               | a row version (an MVCC tuple)                                                        |
| key; the entry `results/<key>`                 | a shared pointer slot                                          | a primary key; the slot of the current version                                       |
| staging, then the no-replace rename (ST7)      | initialise privately, then publish with a release store or CAS | shadow paging; insert under a unique constraint                                      |
| losing publisher adopts the winner (BGS3)      | a failed CAS re-reads the slot                                 | first committer wins                                                                 |
| hold: an `H` line or a lease file (ST11, ST12) | a hazard pointer set, then validated                           | a shared lock; a snapshot holding back cleanup                                       |
| the owner's in-memory hold set                 | a thread-local hazard slot that other threads scan             | a backend's entry in the lock table                                                  |
| mark `.moving-<owner>-<n>` (ST17)              | the mark bit of logical deletion (Harris)                      | an exclusive lock taken without waiting                                              |
| scan of `journals/` and `leases/<key>/` (ST13) | `Scan`: collect every hazard pointer                           | VACUUM reading every backend's horizon                                               |
| rename into `trash/`                           | physical unlink, which is "free" for path users                | removal of a dead version                                                            |
| deletion from `trash/`                         | returning memory to the allocator                              | space reuse                                                                          |
| borrow (ST15)                                  | an optimistic read, validated at its end (a seqlock reader)    | a read-only optimistic transaction (OCC)                                             |
| acquisition; withdrawal `D` (ST11)             | protect, then clear a hazard pointer after a failed validation | lock, then release after an abort                                                    |
| release (ST14)                                 | clearing a hazard pointer after the last dereference           | releasing locks at commit                                                            |
| owner, `owners/<owner>` and its `flock`        | a thread record and its liveness                               | a session whose locks go when it disconnects                                         |
| ST4's probe                                    | (none: threads of one process die together)                    | an accurate failure detector (Chandra and Toueg), complete only while probes succeed |
| garbage collection of a dead owner (ST6)       | adopting a dead thread's retired list                          | aborting a dead session's transaction                                                |
| condemnation (ST23–ST25)                       | a mark that only blocks new protection                         | a tombstone that shadows a version until compaction drops it                         |
| digest record (ST21)                           | (none)                                                         | a tombstone that keeps a summary; a covering-index entry                             |
| `retiring/`, `prune-token`, `pruned` (ST21)    | a sequence lock: a busy flag and a version                     | the in-progress transaction list, a commit counter, a checkpoint                     |
| `v<N>.lock` (ST28)                             | (none)                                                         | a metadata (schema) lock                                                             |
| `end <digest>` in every record (ST35)          | (none)                                                         | a page or log-record checksum against torn writes                                    |
| flush before the rename (ST31)                 | (none: memory has no power loss)                               | force-at-commit; the write-ahead ordering rule                                       |
| failed flush stops durable changes (ST31)      | (none)                                                         | PostgreSQL's crash on a failed `fsync` (`data_sync_retry` off)                       |
| generation id; device and inode under a handle | a tag against ABA                                              | a version id; a never-reused log sequence number                                     |
| fork guard (ST36)                              | a thread record must not be cloned into another thread         | a connection must not be shared after `fork`                                         |

## 3. What hazard pointers contribute

Maged Michael's hazard pointers (IEEE TPDS 15(6), 2004) let threads free
nodes of a lock-free structure that other threads may still be reading. A
reader loads a pointer, publishes it in its hazard slot, fences, and
re-reads the source to check the node is still reachable. A reclaimer frees
only nodes that it had already made unreachable before it scanned every
slot. Timothy Harris's lists (DISC 2001) split removal in two: a node is
first marked deleted, then unlinked; Michael (SPAA 2002) combined the two
techniques.

The store is that combined algorithm, with files in place of words:

- the hold is the hazard pointer;
- the mark is Harris's deletion mark;
- the rename into `trash/` is the unlink.

There is one inversion. A compiler reads a held generation through its path,
so for a path user the unlink is the dangerous step, not the free. The store
therefore scans between the mark and the unlink, where Michael scans between
the unlink and the free. The proof shape stays the same.

The principles, and how the store meets each:

**HP1 — Validate after you announce.** A reader may dereference only after its
hazard pointer is visible to every reclaimer and a re-check shows the node is
still live. In the store, ST11 step 2 lists `leases/<key>/` only after step
1's announcement completed. A batch completes every line before any check.
The file system's linearizability (A2, A3) plays the fence's part. **Met.**

**HP2 — Retire before you scan.** A reclaimer's scan must begin after the
node stopped admitting new protections. Otherwise a reader can validate
between the scan and the retirement. In the store, ST13 opens the scan's
listings only after the mark is created (M1 ≺ M2). Every acquisition that
checks after M1 sees the mark and misses, with one exception: a
replacement's own publication acquisition ignores every mark at its install
(ST18). Its safety comes from elsewhere: it announced before its own scan,
so a collector whose mark came before that scan made it skip, and one whose
mark came after finds its hold. T2 gives that case. **Met, with the
replacement argued separately.**

**HP3 — The removal mark persists until the unlink is done.** Harris's mark is
never cleared on a node that is then unlinked. In the store, ST17's mark is
removed only after the rename, by its own collection or by garbage collection
of a dead owner. A dead owner performs no rename (ST34, ST4). **Met.**

**HP4 — Scan every slot, and count what you cannot read.** In the store, ST13
lists `journals/` and `leases/<key>/` and reads each whole journal. An
unreadable journal or listing counts as a hold, and a journal whose header
is malformed holds every key (ST12). A later complete line of an unknown
form also makes the journal unreadable on that reading, and the parse cache
never advances past it (ST12, ST13): within one layout every line has one
of three forms (ST29), so such a line is damage or a torn read that
overlapped an append, and counting it as nothing would hide a hold
(review 15). A journal with no complete first line holds nothing, which is
safe because no `H` line completes before the header. A journal created after the listing opened
belongs to an acquisition whose announcement follows M1, which HP2 handles.
**Met, within one layout.**

**HP5 — A slot is cleared only after the last dereference, and its pointer
may not escape.** A derived pointer kept after the slot is cleared is a
use-after-free. In the store:

- ST14 releases only after every consumer given a path has finished.
- A withdrawal (`D`) happens only after a miss that handed nothing out and
  closed everything it opened.
- A borrow returns bytes or open handles, never a path (ST15).

**Met.** The proof cannot check "every consumer has finished"; it is the
caller's obligation (BGS4).

**HP6 — Beware ABA.** Validating "the slot still holds pointer p" is fooled if
p was freed and reused. In the store, a hold protects the key, not one
generation ("a hold covers every generation the key has while it lasts"), so
whichever generation step 3 opens is protected and ABA has nothing to fool.
Where one generation must be named, the store uses the generation id
(condemnations, ST24) or device and inode under an open handle (A5, borrows),
neither reused while it matters. Owner names are 128-bit random values that
are never reused (ST2), which keeps a dead owner from coming back. **Met.**

**HP7 — The store-and-load pair needs sequential consistency, or a lock.**
Each side writes and then reads the other's word, the store-buffering
(Dekker) pattern. Under release/acquire alone both sides may read the old
values, and both proceed. Between processes the pattern is safe because of
what the proof assumes of the file system, not because its calls are
linearizable in general: a create, rename or unlink is seen by every later
call that resolves the name (A2), and a listing reports every entry present
throughout it (A3), which is exactly the pair the announce-then-check and
mark-then-scan sides need (proof §1).

Inside one owner the scan **may** read the in-memory hold set instead of the
journal (ST13). That is a memory read paired with a file-system write: the
reader adds a key and then lists `leases/<key>/`, while the collector creates
its mark and then reads the set. The specification says only that the
collector reads the set after creating its mark, and does not say how the set
is synchronized. With a mutex around every access to the set the case is
safe:

- if the reader's insertion entered the mutex first, the collector's later
  read sees it;
- otherwise the collector's mark creation happens before its read of the
  set, which happens before the insertion, which happens before the
  reader's listing, so the listing sees the mark.

With plain or relaxed atomics, the C11 model allows both sides to miss each
other. **This was a gap in the text**; ST13 now requires the lock (§8).

**HP8 — Initialise before you publish.** A node must be fully written before
the store that publishes it. In the store, a staging entry is complete before
the rename (ST7). Across a power loss, its files and directories are flushed
before the rename (ST31, A6). **Met.**

**HP9 — Reclamation is bounded only if readers let go.** Hazard pointers bound
unreclaimed nodes by the number of slots. The store bounds nothing at every
instant: held results stay, and the size bound is eventual (ST10, BGS5). This
is a liveness property, outside the safety proofs. **Accepted, and stated in
the specification.**

## 4. What databases contribute

**DB1 — Atomic commit by one pointer swap (shadow paging; Lorie, 1977).**
Write new pages privately, then make them current with one atomic write. In
the store, publication is staging plus one no-replace rename (ST7). Nothing
ever needs undoing or redoing. **Met.**

**DB2 — A unique constraint makes concurrent inserts first-committer-wins.**
The no-replace rename refuses a second install, and the loser adopts the
winner (BGS3) only when its lookup of the winner is a `hit`: a condemned
winner, or a live mark on the key, makes it keep its own outputs,
unpublished. **Met, with that exception.**

**DB3 — MVCC: versions are immutable, and a version is cleaned up only when no
snapshot can see it.** In the store:

- generations are immutable (ST8);
- holds are per key, so a long build pins only what it uses, unlike one
  global horizon (PostgreSQL's `xmin`);
- cleanup reads every backend's horizon, as VACUUM reads the ProcArray (ST13).

**Met.**

**DB4 — No-wait locking cannot deadlock.** A transaction that meets a conflict
aborts instead of waiting. In the store, no per-key conflict between owners
waits: a lookup that meets a mark misses (ST11), and a collector that meets a
hold or another live mark skips (ST17). Waits exist only inside one owner:
release, close, and an own-hold removal or replacement wait for that owner's
own operations in flight (ST14, ST18, ST34), those operations never wait
on another owner, and ST14 forbids a drain to hold, while it waits, a lock
those operations need, and an operation in flight starts no new
acquisition that a waiting drain would block (a losing publisher's adoption
runs under its publication's own acquisition, BGS3; review 16 showed the
cycle when it did not), and a batch is admitted once, as one acquisition
(ST11). So no cycle forms among the waits these rules govern: an
implementation that adds a wait of its own must show the same. Both sides
can abort at once, though,
since HP7 guarantees only that at least one sees the other. So progress is
not guaranteed: a key under a stream of lookups may never be evicted, and
ST25 states that for condemned generations. **Met for safety; starvation is
possible and accepted.**

**DB5 — Read-only optimistic transactions validate at their end (Kung and
Robinson, 1981).** Read without locks, then check that nothing read was
overwritten. The store's borrow reads through one pinned directory handle,
then checks, last of all, that `results/<key>` is still that directory
(ST15). The check works because no write can change a published generation
(S2), and a generation that left `results/` never returns (ST20). So "still
there now" implies "there throughout". **Met.**

**DB6 — A consistent read of two items needs a double collect (Afek et al.,
JACM 1993).** Read A, read B, read A again: if A is unchanged, there was an
instant at which both values held. A digest-only hit (ST16) pins
`records/<key>`, sees `results/<key>` absent, and checks that the pinned
record is still in place. Record files are never renamed back, and a pinned
inode is not reused (A5), so at the instant of the absence the record was in
place. **Met.**

**DB7 — A tombstone may be dropped only once every version it shadows is
gone from durable storage, or deleted data comes back.** This is Cassandra's
`gc_grace_seconds` problem. In the store, a condemnation is removed only after
its generation moved and `results/` and `trash/` were flushed (ST24, ST25).
Review 6 found the earlier rule broke exactly this. A digest record is
settled, and flushed, before its generation moves (ST21). **Met.**

**DB8 — Write-ahead ordering and force-at-commit.** Data must be durable before
the commit record that refers to it, and a commit is acknowledged only once
durable. In the store, staged files and directories are flushed before the
publishing rename, `results/` is flushed after it, and removals flush before
success (ST21, ST31). Flushes that only add durability could be batched
(group commit); D3's measurement is still to decide that. **Met; the cost is
open (§8 of the specification, question 2).**

**DB9 — A failed `fsync` is fatal.** After PostgreSQL's 2018 discussion of
`fsync` error reporting, a failed data flush crashes the server rather than
being retried. In the store, ST31 makes a failed directory flush end every
durable change of its owner, and ST8 limits who may consume a file's
writeback error. The one hole left is an error forgotten before anyone
waited for it, when memory pressure evicts the inode. The store states it
(ST8) and asks in §8 question 5 whether to close it. **Met, with the stated
residue.**

**DB10 — A checkpoint is valid only if no transaction was in progress and the
commit counter is unchanged.** A snapshot records in-progress transactions,
and a seqlock reader retries if the version moved (Lamport, 1977). In the
store's prune (ST21):

- `retiring/` entries are the in-progress list;
- `prune-token` is the commit counter, made fresh and never reused;
- `pruned` is the checkpoint.

**Met, in a weaker form than a database checkpoint.** A change can create
its entry after a skipper listed `retiring/` and before it read the token,
so a skip can overlap a change in progress. Such a change's token
replacement makes the next prune scan. And a certificate covers the changes
before its scan began, not every manifest that became droppable: ST21
accepts two outcomes that keep a droppable manifest (a list write that puts
an entry back, and a generation the scan saw that a crash then lost). T6
states exactly what holds.

**DB11 — Locks are not logged, because a crash ends every session.** In the
store, journals, marks and lease files need no flush: after a reboot every
owner is dead (ST31). Recovery is garbage collection of dead owners, which
can run again after a crash midway. **Met.**

**DB12 — Dropping a schema needs an exclusive metadata lock or a maintenance
window.** In the store, a layout is collected under an exclusive `flock` on
`v<N>.lock` while every user holds it shared (ST28). The layouts before 7 have
no lock, and ST29 asks for a person's maintenance window. No better answer
exists without changing the old code. **Met, within that limit.**

**Where the analogy breaks.** A database mediates every read, but a compiler
reads `results/<key>` itself. So the store cannot revoke access, and it
condemns in place rather than moving a corrupt generation (D2). A database
index scan is a snapshot, while a listing guarantees only A3: the entries
present for the whole listing are reported. The proofs use no more than A3.

## 5. Invariants, in the store's terms

Each invariant is maintained by the rules named. An invariant marked
_inductive_ holds initially (an empty store), and each rule-conforming step
preserves it.

- **I1 (liveness is exact and permanent):** an owner `o` is alive exactly while
  `owners/<o>` exists and the open file description it locked is still open
  and locked. `o` performs no store operation unless alive.
  Once dead, `o` never becomes alive again. (ST3, ST4, ST5, ST34, ST36; A4.)
- **I2 (everything an owner made, it made while alive):** every journal, lease
  file, mark, condemnation, staging entry, `retiring/` entry and
  `eviction-due` claim named for `o` was created after `o` registered and
  before it died. (ST3's last sentence, ST34.)
- **I3 (announcements persist):** from the completion of an acquisition's
  announcement until the acquisition withdraws it, its owner releases, or
  its owner dies, the announcement stays visible to a collector's scan: an
  `H` line counted above its `D` lines, a lease file, or a member of the
  in-memory set. After the owner dies, garbage collection may move its
  journal, and the hold protects nothing more: its consumers have lost their
  guarantee (ST14). (ST6, ST11, ST12, ST14; inductive.)
- **I4 (marks persist):** a collection's mark exists from its creation until
  after its rename, if any. (ST17; inductive.)
- **I5 (one way out):** within one layout that is in use (its `v<N>.lock`
  held shared, so no retirement sets it aside, ST28), and while the machine
  runs, `results/<key>` changes only
  by an install onto an absent name (ST7) or a collector's rename into
  `trash/` (ST17). Nothing leaves `trash/` but by deletion (ST20), so a
  generation that left `results/` never returns while the machine runs. A
  power loss may undo a move whose flush had not completed (A7), which T7
  treats.
- **I6 (immutability):** no process creates, modifies, renames or removes
  anything beneath a published generation, and its files are read-only.
  Deletion from `trash/` unlinks, after making directories writable again
  (ST8); it never writes a file's bytes. (ST8, ST20; the caller's precondition
  on its actions' descendants.)
- **I7 (a condemnation outlives its generation's stay):** a condemnation naming
  generation `g` at key `K` is removed only after `g` left `results/<K>` and
  `results/` and `trash/` were flushed. (ST24, ST25.)
- **I8 (a digest record comes from a valid inspection, and no other move
  leaves it):** two facts, each from ST21.
  - (a) `records/<K>` is written only from an inspection, made under the
    writer's mark, that found the generation it names `valid`. It holds
    that generation's published digests and the diagnostics checked against
    its record (ST19, BGS5).
  - (b) Every move of a generation of `K` other than that eviction's first
    removes `records/<K>`, or replaces it with the record of a later valid
    inspection, and flushes `records/` (ST21): the previous record file never
    survives the settlement, though the name may hold a new one. And the
    eviction flushed `results/` before writing the record, so the record is
    never durable while the install it describes is not (ST21).

  Neither says that an eviction moved anything: the record exists from its
  write, before the move. That is why a digest-only hit rests on the
  absence it observes (DB6), not on an eviction history.
  (ST19, ST21, ST23.)

- **I9 (a change in progress is visible):** from before a change that can make a
  manifest droppable until after the token that follows it is durable,
  `retiring/` lists the change's entry, or the token differs from every
  token read before the change. (ST21.)
- **I10 (durable means complete):** every generation durable at `results/<K>`
  had every file and directory in it flushed before its rename. (ST31, A6.)

## 6. Theorems

**T1 (S8: the probe is an accurate failure detector).** Accuracy: if a
process judges a registered owner `o` dead at time `t`, then `o` performs no
store operation after `t`. Completeness, conditionally: once every process
sharing `o`'s open file description has exited or closed it, a probe that
opens `owners/<o>` and tries the lock without an error judges `o` dead. A
probe that keeps failing (`EACCES`, say) judges `o` alive every time, the
safe direction, so completeness needs a probe that succeeds.

_Proof of accuracy._ ST4 judges `o` dead in two cases:

- **Its shared `flock` was acquired.** Then no descriptor holds the exclusive
  lock, which by A4 means `o`'s close unlocked it or every holder exited. Its
  close unlocks only after `o` stopped (ST34), and `o` exiting stops it.
- **`owners/<o>` was absent.** The file is removed only by `o`'s close, after
  it stopped (ST34), or by garbage collection, which removes it only after
  judging `o` dead (ST6): by induction on the judgements, `o` had stopped.
  Before registration, `.new-<o>` is never an owner (ST4), and `o` creates
  nothing before its post-registration check (ST3).

Every other probe outcome reads "alive", so errors err towards "alive". A
forked child that keeps the lock keeps `o` alive, and it cannot act as `o`
(ST36), so no operation is attributed wrongly. By I1 the judgement stays
true: a name is never re-registered (ST2, ST5), short of a collision of
128-bit random values. _Completeness_ is A4 (the kernel drops the lock
with the last reference) plus the probe's success, which nothing
guarantees. ∎

This is why a process may cache "dead" forever but "alive" for one pass
only (ST5). Accuracy is permanent; the absence of a judgement is not.

**T2 (S1: hold safety).** Let `R` hold `K` and use a generation it opened,
installed or handed out at ST11 step 3, until `R` releases or dies. No
collector `C` moves that generation in between, except a removal or
replacement by `R` itself under ST18.

_Proof._ Section 5 of the specification gives the case analysis. Here it is
the hazard-pointer lemma with its premises named.

- R's calls: H1, the announcement; H2, the check's listing; H3, the open
  of `results/<K>` or the install rename. H1 ≺ H2 ≺ H3 (HP1).
- C's calls, in one collection: M1, the mark's creation; M2, the scan's
  listings; M3, the rename into `trash/`; M4, the mark's removal.
  M1 ≺ M2 ≺ M3 ≺ M4 (HP2, I4).

Suppose M3 moves the generation R uses. The calls H3 and M3 may overlap,
so the proof uses points inside them, not `≺` between them: R observed the
generation at `results/<K>` during H3, so M3's rename took effect after that
observation. The chain needed below is: H2 ended, then H3's observation,
then M3's effect, then M4 started.

**R is an ordinary acquisition:** H2 found no mark of a live owner.

- **If H1 ≺ M2:** C's scan reads R's announcement, which persists while R
  lives and holds (I3). The reading may come from ST13's parse cache. The
  cache keeps only complete lines of a known form, so a reading that began
  after H1 returned either reads the `H` line afresh, whole (A2), or meets
  a torn line, which makes the journal unreadable and so a hold on every
  key (ST12, ST13); the review-15 schedule in which a cache kept a torn line
  as nothing is excluded by that rule. R is alive, so T1 keeps C from
  discounting it. C finds the hold (HP4) and does not move: contradiction.
- **Otherwise M2 starts before H1 returns.** Then M1 ≺ M2, M2 starts before
  H1 returns, and H1 ≺ H2, so M1 ≺ H2 (§1). And M4 starts after M3's
  effect, which is after H3's observation, which is after H2 ended. So C's
  mark existed for the whole of H2's listing (I4), and A3 makes the listing
  report it. C is alive while it acts (I1), so R counts the mark and
  misses: contradiction with R reaching H3.

**R is a replacement's publication** (ST18): its check H2 ignores every
mark, so the second case fails as stated. R's announcement H1 precedes its
own scan S, and S listed `leases/<K>/`.

- **If H1 ≺ M2:** as above, C finds R's hold.
- **Otherwise M2 starts before H1 returns.** Then M1 ≺ M2 and H1 ≺ S give
  M1 ≺ S (§1). C's mark lasts until M4, which starts after M3's effect,
  after H3's install took effect, after S ended. So S's listing reports C's mark (A3), and
  the replacement skips without installing anything: contradiction with R
  reaching H3.

Every generation R reaches is at `results/<K>` when R opens it, and I5 keeps
anything but a collector from changing that entry. ABA cannot arise, since
the hold names the key (HP6). When R and C are one owner, the in-memory set
replaces the journal, and the same argument holds under the lock of HP7.
The exception is ST18's: an owner's own removal or replacement ignores its
own holds. That is safe only under the caller's guarantee that no consumer
remains, with the owner's acquisitions of the key excluded. The guarantee
carries the owner's hand-off count for the key, read when it was given:
a consumer started after the word was handed its path by an acquisition
that raised the count after that read, and the remover reads the count
again only once its exclusion holds, after every such acquisition ended.
So a hand-off the word does not cover always shows as a changed count, and
the remover skips; one the word covers had its consumer finish before the
word. A consumer started after the word from a path the caller already held
is one no count sees: ST18 makes the word promise that the caller starts
none until the removal ends (review 17 found the gap), and the argument
assumes it, as a caller obligation in §7. (Review 16 found a schedule that defeated the earlier rule, which took
its first reading when the removal began.) ∎

**T3 (S2: immutability).** Immediate from I6, under ST8's precondition that
no process an action started still writes its outputs. ∎

**T4 (S3: no mixed reads).**

_For a holder's consumer._ By T2 and I5, `results/<K>` names the same
generation from H3 for as long as the owner lives and holds `K`, except
that the owner itself may remove or replace it under ST18. ST18 allows that
only once no consumer it started still uses the generation, and T2's last
paragraph shows that a consumer started after the caller's word makes the
removal skip, so for every outstanding consumer the path is stable. By I6
that generation does not
change, so every path a consumer reads resolves into one unchanging
generation.

_For a borrower._ Its handle pins the directory it opened at
`results/<K>`, and its device and inode cannot be reused while open (A5).
Its last step finds that directory still at `results/<K>`. By I5 a
generation that left never returns, so it was there throughout. By I6
nothing beneath it changed. Every file the borrower read was opened relative
to the handle, so all of them belong to that one generation. Any failed step
discards the answer.

Neither kind of reader is ever handed a path into the store except under a
hold (HP5). ∎

**T5 (S4: a condemned generation serves no new reader).** Let condemnation
`c` naming `g` exist when a reader's listing of `leases/<K>/` opens.

_For a borrower._ Its listing is step 4, and step 5 finds `g` still in place.
By I7, `c` cannot be removed before `g` leaves, and `g` had not left by step 5. So `c` existed throughout the step-4 listing, and A3 reports it: a miss.

_For a holder._ The check H2 is the listing. A condemnation naming `g` is
made only by a process that read `g` in place (ST23), so `g` was at
`results/<K>` before `c` existed, and so before H2's listing opened. If R
opens `g` at H3, `g` is there then too, and by I5 it never left in between
(a generation that leaves never returns while the machine runs). By I7, `c`
could not be removed before `g` left, so `c` existed throughout H2 and A3
reports it. `.condemned-unidentified` names whatever generation at the key
has no id and may predate it, so I7 does not apply to it as stated; it
does no harm, since a generation without an id is corrupt anyway (ST16). R sees it, and the generation id it opens at H3 is the one `c`
names (ST11 step 3). The outcome is not served; which outcome it is follows
ST16's precedence (a live mark seen in the same listing makes it `busy`
before `corrupt`).

A process that found `g` corrupt and could not condemn it refuses `g` by
itself for its life (ST23), digest-only hits included. Readers that checked
before `c` existed keep `g`; the contract allows that ("existing holders keep
their paths"). ∎

**T6 (S5 and S6: digest records and prune certificates).**

_Digest records._ A digest-only hit pins `records/<K>`, sees `results/<K>`
absent, and finds the pinned file still at its name. This is DB6's double
collect, so at the instant of the absence the record was in place. By
I8(a), the record came from a marked inspection that found the generation
it names `valid`, and holds its published digests. By I8(b), no move other
than that eviction's has happened since without removing it. The proof
claims no more than that: it does not claim the generation was evicted,
only that the record describes a generation that was published and valid.
Since the eviction flushes `results/` before writing the record (ST21), a
power loss cannot keep the record and lose the install it describes; so a
condemnation of that generation, made after the record, still finds the
generation in place after a reboot, and the record serves nothing while it
is there (codex review 15, finding 4). A
generation the process refused is not served (ST16, ST23). The refusal check
comes last, under the lock that adds refusals: refusals only accumulate, so
"not refused at the end" implies "not refused at the absence". Checked
first, it could be overtaken by another thread's refusal before the absence
(codex review 13, finding 1).

The digests are those publication took (ST19 copies them without
rehashing). So the record is exactly as true as publication's hash, and
that is ST8's residue, not a new one.

_Prune certificates._ The ordering lemma: if a change X that can make a
manifest droppable replaced the token before a skipper's final token read,
the certificate the skipper matched came from a scan that began after X's
change. Separately, while X's `retiring/` entry exists, no prune that lists
it certifies or skips (ST21, immediate).

A skipper S lists `retiring/` empty, then reads `pruned = t`, then reads
the token last and finds `t` (ST21's order). Each read takes effect when it
resolves the name, at its open: a replacement after that open does not
change the bytes the open file holds, so "S's last read" below is the
open of `prune-token`, not the read of its bytes. The certificate `t` was written
by a prune P that read `t` before its scan. Let X's token replacement
complete before S's last read.

- Tokens are fresh and never reused. The token read last is `t`, so `t` was
  current at that read, and the replacement that issued `t` was the last one
  before it. X's replacement completed before S's last read, so it was that
  replacement or an earlier one.
- P read `t` after `t` was issued, so after X's replacement, which follows
  X's change (I9's order). P's scan began after that read, so after X's
  change.

That is the lemma; it is about order, not about what the scan concluded.
At the level of manifests it gives this: a skip never rests on a scan that
began before a change whose token it saw replaced. What such a scan sees
can still keep a droppable manifest, in the two ways ST21 accepts: a
manifest-list write that puts back an entry the prune dropped, and a
generation the scan saw that a crash then lost. Each costs a kept manifest
and a miss, never a wrong hit, and lasts until the token next changes.

Three other cases:

- **X's replacement comes after S's last read.** X is not covered by this
  skip, and X may even have created its entry after S's listing, so S can
  skip while X is in progress; so can any number of skippers whose listing
  came before X's entry and whose last read came before its replacement.
  Each such skip defers the prune, and the first prune that reads the token
  after X's replacement scans, since no certificate names that token yet.
  The deferral is bounded neither in count nor in time, since a live X
  may pause for as long as it likes; skips on the old token stop at the first
  open of `prune-token` after X's replacement, and after a reboot by the
  durable-entry argument below.
- **X stops before replacing the token, by a crash or its owner's death.**
  Its entry is flushed before the change (ST21), so it survives a reboot.
  While it is listed, no prune certifies or skips. Garbage collection
  replaces the token, flushes it, and only then removes the entry, which is
  the first case.
- **Power is lost after X renamed its new token into place but before the
  flush.** The old token may come back after the reboot, so freshness alone
  does not show the change was seen. X's entry, though, is removed only
  after the new token is flushed (ST21), so it is still there: no prune
  certifies or skips until garbage collection durably replaces the token
  and then removes the entry.
- **Number of agents.** The lemma involves three: the certifier, the
  change and the skipper. Codex enumerated 27,720 interleavings of one
  five-step certifier, one four-step retirement and one three-step skipper
  (review 14) and found none violating it; the old read order failed in the
  same model.

The read order matters. Codex's review 13 (finding 7) shows a skipper that
reads the token first: it reads `t`, then X runs whole and replaces `t`,
then a stale prune writes `pruned = t`, and the skipper compares its saved
`t` with that certificate and skips. Every hypothesis above holds except
that `t` was current at the last read. An earlier draft of this proof
assumed the comparison atomic, which is why ST21 now fixes the order. A
certificate that names a token X replaced is no longer current, so it
authorizes nothing, whenever it was written (review 12, finding 10); a
prune that read X's new token may certify it, and its scan began after X. ∎

**T7 (S7: crash consistency).**

- **Complete or absent.** By A7 a rename whose old name was durable is found
  done or undone. By I10 and A6, a generation whose install survived has
  every file and directory flushed before it, so it is complete then. A
  generation whose install was lost is not at `results/<K>`.
- **Still complete when a move is undone.** A move into `trash/` whose
  flush did not complete may be undone, and the generation is back at
  `results/<K>`. It is still complete, because nothing in it was deleted
  where the deletion could survive: deletion from `trash/` begins only
  after `results/` and `trash/` were flushed since the move (ST20), so by
  A6 the move is durable before any deletion is. Layout asides have the
  same barrier: the top directory is flushed before the aside is deleted
  (ST28).
- **Removals that reported success stay done.** A removal flushes
  `records/`, `results/` and `trash/` before reporting success (ST21), and
  A6 keeps a later change in another directory from reaching the disk
  before them. A move that never reported success, an eviction's included,
  may be undone by a power loss, which only brings back a complete
  generation (above).
- **No resurrection.** A condemnation's removal follows the flush of its
  generation's move (I7). A digest record's removal is flushed before the
  move it precedes (ST21). Both are DB7's rule.
- **No change on unknown state.** After a failed directory flush the owner
  makes no further durable change (ST31). By A7, no other process sees a
  flush succeed over the lost change either.
- **No recovery pass.** Every owner is dead after a reboot (DB11), so
  nothing waits on their entries, and garbage collection reclaims them once
  it runs and its probes succeed (T1, T8).

All of this holds on storage that honours a flush. ∎

**T8 (liveness, conditional).** Progress holds only under premises nothing
in the store guarantees:

- maintenance (eviction, garbage collection) actually runs again;
- probes succeed (T1's completeness);
- inspections are conclusive, and storage accepts changes;
- some pass meets no conflicting live mark or hold on the key.

Under them:

- **A dead owner's state** stops counting once T1 judges it dead, and
  garbage collection then removes its marks, leases and journals. A
  `retiring/` entry is different: it stays until garbage collection has
  replaced the token (ST21), and a condemnation stays until a collector
  removes it (ST24).
- **Nothing a live process waits for survives its owner** (ST30), except
  through a forked child that keeps the lock (ST36).
- **A free condemned generation leaves** at the first collection that is
  allowed to move what its inspection reports (an eviction or replacement
  moves `other`, garbage collection does not, ST19) and meets neither a
  hold, a foreign mark, nor an inconclusive inspection (ST25).
- **The store bound is reached** at the next eviction after growth is
  signalled (ST10), when that eviction finds enough bytes it may move:
  results no live hold protects, and records and probe blocks past the
  age that protects new ones (BGS5). Bytes still too young are the next
  pass's, and a pass comes only with growth or maintenance; ST10 also names
  one schedule that loses the signal. The bound is therefore eventual only
  if growth or maintenance keeps coming.

None of these is guaranteed under unbounded contention (DB4).

## 7. What the proofs rest on

The theorems are only as strong as their trusted base. It is the list below,
and nothing else.

- **File-system assumptions A1–A7** (§5 of the specification). A1, A2 and A5
  rest on the kernel's locking (§1). A3 is required of every backend
  (VFS VFO7), MemVfs included. A6 and A7 hold only on storage that honours a
  flush, and no in-kernel test establishes them.
- **Freshness.** Owner names (ST2), generation ids and prune tokens (ST21)
  are 128-bit random values, assumed never to collide. Exclusive creation
  does not prevent reuse of a name that was deleted; only that assumption
  does.
- **One tree.** Every process sharing the store sees one tree on a file
  system ST32 allows.
- **Caller obligations.**
  - Consumers finish before release (ST14, BGS4).
  - Own-hold removal has no consumer left, and the caller starts none from
    a path it already holds until the removal ends (ST18).
  - No action leaves a writer behind, and none hides an output write error
    (ST8, BGS2).
  - No process waits on an output's writeback before the publisher opens
    its description; nothing else in the process waits on that description
    until the publication's flush returns; and no child forked without
    `exec` waits on a description it inherited (ST8).
  - Nothing outside the store closes or unlocks an owner descriptor, in any
    process sharing its descriptor table (a `clone` with `CLONE_FILES`)
    (ST36).
  - Whatever the platform: no fork without handlers from inside a store
    operation that then resumes the operation in the child, nor a child
    that resumes a fiber its parent left parked inside one; no process
    sharing its parent's memory (`vfork`, `CLONE_VM`) calls the store
    before it runs another program or exits; and no store is opened in a
    process that shares its descriptor table with another (`CLONE_FILES`
    without `CLONE_VM`) until it runs another program or unshares it
    (ST36). This list is meant to be ST36's whole; ST36 is the authority.
  - Where no marker page exists, also ST36's handler and lineage
    exclusions.
- **Stated residues.**
  - ST8's inode-eviction window: a result may hold what the disk held.
  - ST21's manifest-list write-back: it costs a miss, never a wrong hit.
  - D65's between-samples shortages: a build-graph policy, outside these
    proofs.
- **Not verified on real systems.** A3 under churn on every file system ST32
  allows; APFS directory `F_FULLFSYNC`; btrfs recovery ordering; a real PID
  namespace lineage; FreeBSD's and macOS's branches.

## 8. What the views surfaced

1. **The in-memory hold set needs synchronization (HP7).** ST11 and ST13 let a
   collector read its own owner's in-memory set, but did not say how the set
   is synchronized, and the proof of T2 for one owner needs it. ST13 now
   requires one lock for every access, withdrawals included: sequentially
   consistent atomics alone would not do, since two counted updates made as
   separate loads and stores can lose a hold (codex, review 14). §6's ST13
   row races two threads of one owner on one key. The same
   reasoning applies to ST23's process-local refusals, which ST23 now also
   puts under one lock.
2. **Mutual abort is possible (DB4).** Both a lookup and a collector can back
   off in the same race. That is safe, and only progress suffers. ST25 says so
   for condemned generations, and the same is true of any key under steady
   lookups. Stating it once, generally, would make the progress claims exact.
3. **Earlier database suggestions still open.**
   - Batching flushes that only add durability (group commit, DB8), which D3
     will decide.
   - Atomic replacement with `RENAME_EXCHANGE`, which would remove the
     absent window during a replacement.
   - Merging recency by maximum, which would make ST26 exact.

   The prune token became `retiring/` entries plus a token, which is DB10's
   design, after review 6.

4. **Mechanizing the proof.** T2 involves two agents and T6 three, each over
   a handful of steps. An exhaustive check over MemVfs schedules (§6 of the
   specification) would make them machine-checked. Codex has already
   enumerated T2's 792 interleavings of one replacement against one
   eviction (review 12) and T6's 27,720 of a certifier, a retirement and a
   skipper (review 14), without a counterexample.
5. **What review found in this argument.** Codex's review 13 (finding 7)
   broke the first T6, which assumed the skipper's comparison atomic.
   Review 14 found these overstated, each corrected above:
   - I8 claimed an eviction history that ST21 does not give;
   - T2 left out the replacement's install and misused `≺` for overlapping
     calls;
   - T4 forgot an owner's own replacement;
   - T6 inferred what the scan saw from when it began;
   - T1 claimed completeness without a successful probe, and I1 said
     "unlocked";
   - T7 and S7 covered removals that never reported success, and left out
     the deletion barrier;
   - T8 claimed progress without its premises;
   - HP2, HP4, DB2, DB4 and DB10 were broader than the rules.

   None of these changed a rule of the model, except ST13's lock (above).

   Reviews 15 (codex, and an independent Claude review) found more. Three
   needed rules:
   - the parse cache could keep a torn line as holding nothing, hiding a
     hold (ST12 and ST13 now count such a line as unreadable and never cache
     past it);
   - a journal whose header failed held every key for its owner's life
     (now it holds nothing);
   - a digest record could outlive an unflushed install and then serve a
     generation condemned after it (the eviction now flushes `results/`
     first, ST21).

   The rest were overstatements, corrected above: holds protect only once
   their check passed (S1); S3 holds for a holder's consumer only while its
   owner lives; T2 compared overlapping calls with `≺`; T5's holder case
   leaned on T2 circularly; I5, I6 and I8(b) needed scope; T6's last cases
   and T8's premises; DB2's adoption; §7's fork obligations.

   The Claude review of round 16 found T5's holder step unsupported (now
   argued from ST23's finder), S6 broader than T6, and a wait cycle DB4
   missed: a release waiting for a publication whose adoption started a new
   acquisition (BGS3 now runs it under the publication's own).

Nothing else in either outside view contradicts a rule of the model.
