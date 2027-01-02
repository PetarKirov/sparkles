# Layout 7: implementation plan

How the [store memory model](../../../specs/store/memory-model.md) reaches
code. The owner approved starting it; the coordinator's rules apply:

- test-first, with a deterministic race test for each rule that fails before
  its fix;
- small atomic commits, each green on its own;
- local only, no push;
- the branch is rebased onto `main` once #797 lands, and later reviews of
  the specification are tracked in the code.

## Where the code stands

`libs/store/src/sparkles/store/store.d` (about 4,500 lines) implements
layout 6. It already has the protocol's shape: per-holder journals, lease
files, `.moving-` marks, eviction with digest records, verification,
replacement and older-layout collection. It differs from the model in its
foundations:

| Layout 6                                         | Layout 7 (rule)                                                                           |
| ------------------------------------------------ | ----------------------------------------------------------------------------------------- |
| liveness from an injected `holderAlive` callback | an exclusive `flock` on `owners/<owner>`, probed by others (ST3, ST4, ST5, ST34)          |
| `holders/<holder>`, one journal per process      | `journals/<owner>-<gen>`, sealed after a failed append, with `D` withdrawals (ST11, ST12) |
| a mark per holder                                | a mark per collection, `.moving-<owner>-<n>`, scan after the mark (ST13, ST17)            |
| corruption moved to `trash/` at once             | condemned in place, moved when free, refused for the process's life (ST23–ST25)           |
| `pruned` alone                                   | `retiring/`, `prune-token` and `pruned`, read in ST21's order                             |
| no layout lock                                   | `v7.lock`, shared by users, exclusive to collect (ST28)                                   |
| `output.log` inside `out/`                       | `diagnostics` beside `record` (BGA7)                                                      |
| outputs digest over files only, unescaped        | length-prefixed, directories included (BGS6)                                              |
| digest records without their source              | naming the source generation, checked against refusals last (ST16, ST21)                  |
| flushes as layout 6 has them                     | ST31's flushes and fail-stop after a failed directory flush; ST8's one description        |

## Structure

The rules become modules beneath `sparkles.store`, each testable on MemVfs
(VFM3's hook interleaves participants, VFM7 gives processes and locks,
VFM8 crash images, VFM9 faults), with `Store` kept as the build graph's
facade:

| Module       | Rules                                   |
| ------------ | --------------------------------------- |
| `owners`     | ST2–ST6, ST34, ST36 (with `fork_guard`) |
| `journal`    | ST11–ST14, ST33                         |
| `collect`    | ST17–ST20, ST22                         |
| `lookup`     | ST15, ST16                              |
| `condemn`    | ST23–ST25                               |
| `retire`     | ST21                                    |
| `publish`    | ST7–ST10, ST30, ST31, ST35              |
| `recency`    | ST26, ST27                              |
| `layout`     | ST28, ST29                              |
| `filesystem` | ST32                                    |

## Milestones

Each milestone is a few commits: the rule's tests from §6 of the
specification first (failing), then the code. The layout constant becomes 7
with the first commit that writes the new layout; until the branch merges,
every later commit refines layout 7 in place (layout versions may be bumped
freely, and nothing outside this branch writes 7).

1. **Owners and the layout lock.** ST2, ST3, ST4, ST5, ST34, ST6's dead-owner
   reclamation, ST28's lock and ST36's guard on every operation. Tests:
   registration races with garbage collection, a probe's every outcome, a
   forked child keeping the lock, close unlocking before closing.
2. **Journals and holds.** ST12's format and sealing, ST11's announce-then-check
   with withdrawal, ST33, ST13's scan and parse cache, ST14's release, the
   in-memory set under one lock. Tests: §6's ST11–ST14 rows, the one-owner
   race on the in-memory set.
3. **Collection.** ST17's mark, scan and move; ST18's own holds and
   replacement order with its three abort points; ST19's inspection table;
   ST20; ST22. Tests: §5's handshake schedules on MemVfs, the 792
   interleavings codex enumerated (replacement against eviction), each
   abort point.
4. **Lookups and borrows.** ST15's five steps in order, ST16's outcomes and
   precedence, the digest record's double collect with the refusal check
   last. Tests: §6's ST15 and ST16 rows.
5. **Corruption.** ST23's condemnation and process-lifetime refusal set,
   ST24's checks on every serving path, ST25. Tests: §6's ST23–ST25 rows,
   the concurrent refusal of review 13.
6. **Retirements and prunes.** ST21: `retiring/` entries, tokens, the
   certificate and the skip's read order, removal durability. Tests: §6's
   ST21 row, including the 27,720-interleaving model of review 14 as a
   schedule test.
7. **Publication and crashes.** ST7, ST8's modes and one description for hash
   and flush, ST9, ST10, ST31's flush order and fail-stop, ST35, ST30.
   Tests: VFM8 crash images cut after every operation of publication,
   record replacement, condemnation, collection and layout retirement.
8. **Recency.** ST26, ST27. Also milestone 7's missing crash images: a
   digest record's and a manifest list's replacement, and a layout's
   retirement (ST31).
9. **File systems.** ST32's allowlist, no-replace rename probe, `tmpfs`
   `inode64` (VFB11), A3 under churn on the real backend.
10. **Build graph.** Also review 18's open tests: the `fast/` sweep race,
    inode reuse in verification, the wrong-kind retry, crash-image pairs and
    mixed write fates, the seal's descriptor identity.
    BGS6's outputs digest and directory entries, BGA7's
    `diagnostics` file, BGS5's checked copy, BGS12's facts, BGS13's blob.
    Tests: the build graph's rows (an empty directory changing a consumer's
    key, a declared `output.log`, damaged diagnostics on every path).

Milestones 1–3 are the foundation and go in that order; 4–8 depend on them
and on each other only lightly; 9 and 10 can go in parallel once 7 is done.

## Progress

- **Milestone 1 done:** `owners.d` (ST2–ST6, ST34), `layout.d` (ST28),
  `fork_guard.d`'s operation count (ST36), the store on layout 7 with the
  fork check and the operation count on every operation, ST29's collection
  of older layouts on request only, ST6's reclamation of dead owners.
- **Milestone 2 done:** `journal.d` (ST12, ST13), `holds.d` (ST11, ST12,
  ST14, ST33), the store's journals and lease files, withdrawal on a miss,
  the acquisition gate, reliance counts for concurrent lookups.
- **Milestone 3 in part:** ST17's mark per collection and dead marks left
  to garbage collection (with ST4); ST18's word, hand-off count, exclusion
  and replacement order; ST19 for removals (deciding again under the
  mark); ST20; ST22. Moved to milestone 4, which brings the inspection it
  needs: ST19's table of outcomes and eviction's decision under its mark.
  Still to do: the replacement's abort points as ST18 lists them (with
  ST21's `retiring/` entries, milestone 6), and the interleaving tests.
- **Milestone 4 done:** ST16's outcomes reported by `find`; the digest
  record's double collect with the refusal check last. Brought forward
  from milestone 7: ST7's generation ids and ST35's `end <digest>` line on
  every record file (format 5). Eviction's inspection under its mark
  (ST19). A read-only borrow checks condemnations before its final
  identity check (ST15), through the same lookup.
- **Milestone 5 done:** ST23's condemnation in place and the process's
  refusal set, ST24 on every serving path, ST25's collection of condemned
  generations first; the build graph replaces an entry its lookup found
  corrupt.
- **Milestone 6 done:** ST21's retirements around every change that can
  make a manifest droppable, begun before the digest record goes and ended
  after the operation's unmark; the token replaced after; the prune's
  certification and skip in ST21's order, on proof of absence only; the
  digest record's flushes; garbage collection settling a dead owner's
  retirement; a removal's final flushes; removal of digest records by
  selector; the records bound dropping a record under its key's mark;
  record files written through `staging/` (ST35).
- **Milestone 3's remainder done:** the replacement's abort (ST18) and one
  typed ST19 inspection for every collector.
- **Milestone 7 done:**
  - ST7: install only by a no-replace rename (with review 17's answers).
  - ST8: a staged generation sealed before its rename: kinds and links
    checked; each file hashed, checked against its record, made read-only
    and flushed through one description; directories `0555`.
  - ST9: outputs given back writable; failure to give them back or to link
    them reported.
  - ST10: `eviction-due` before and after each rename; a dead claim renamed
    back.
  - ST31: the staging entry flushed before the rename and `results/` after
    it; every opener flushing the fixed directories; a failed directory
    flush stopping the owner's durable changes; `F_FULLFSYNC` on macOS.
  - ST35: record files staged in `staging/`.
  - Tests: crash images cut before every backend call of publication,
    replacement, condemnation, eviction, removal and garbage collection
    (ST31), and an owner killed at every call of its publications, eviction
    and removal (ST30); both `@slow`.
  - Not covered: `F_FULLFSYNC`, untested without macOS. (The crash images
    of a digest record's and a manifest list's replacement and of a
    layout's retirement went in with milestone 8.)
- **Milestone 8 done:** ST26's use lines (`U <seconds> <key>`), one per key
  an hour by the monotonic clock, written on publication, on a blob read,
  for each hit the build graph adopts and each action a whole-run record
  serves when it is reached (one append at the run's end); recency from
  the uses alone, publication only when none names a result; ST27's lists
  dated by their lead's last use. Milestone 7's missing crash images:
  digest-record and manifest-list replacement, layout retirement, with
  every record file present whole in every image.
- **Milestone 9 done:** ST32's allowlist (with ZFS, D9, the owner's
  decision), a `tmpfs`'s `inode64` read from its
  mount options, every protocol directory and lock file checked to lie in
  the top directory's one tree, an owner file outside it counted alive, and
  the writable opener's probes of `flock`, no-replace rename and the
  directory rename into `results/`. A3 tested under churn on the real
  backend (here, ZFS). Not run: the other allowlisted file systems, macOS.
- **Reviews:** the Claude review 17 of milestones 1–3 found ten defects in
  how `store.d` composed the modules; codex's review 17 of milestones 1–6
  found 3 blockers and 21 other findings. All are answered
  ([review-17-response.md](./review-17-response.md)). Left to later
  milestones from them: BGS6's canonical output digest and BGA7's
  diagnostics (milestone 10).

## Verification at each step

- `dub test` for every package a commit touches (`:base`, `:store`,
  `:build-primitives`, `:build-graph`), with counts recorded.
- `ci commits build-each` over the series before reporting it done.
- A codex implementation review at the end, as the specification was
  reviewed.

## Open before code

- The rebase onto #797 is done (onto `130921e58`). Its key check is wider
  than ST1's and is narrowed in milestone 1.
- D65 is decided: only an allowlisted failure is cached (BGA9), and every
  failure and test run goes into a failure history (BGA13, its storage
  proposed in D66). Both are in milestone 10.
- Later reviews of the specification are folded in before the milestone
  they touch.
