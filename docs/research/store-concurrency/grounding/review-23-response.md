# Response to review 23

How the revision answers [codex's review 23](./review-23-codex.md) of
`189637954`, the commit that answered review 22.

Each schedule was traced against the code before it was accepted. Every
code fix has a test that failed before it: the fix reverted, or a mutation
restoring the old behaviour. The exceptions are named in their rows.

After this round, at the coordinator's request, the run's coordination
logic moved into a module of its own, and an interleaving harness now
explores its schedules (described below). The harness replaces a
hand-built seam per finding.

## The three blockers

| Finding                                                                                           | Disposition  | Where and how                                                                                                                                                                                                                                                                                                                                                                                        |
| ------------------------------------------------------------------------------------------------- | ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Recursive materialization publishes under an obsolete key                                         | fixed (code) | `5650669a5`. Each level keeps its inputs' verdict apart. A producer whose own producers differed runs on the new bytes, but its outputs stay in the run unpublished, and the verdict goes up to every waiter. Test `build_graph.execute.BGS5.staleKeyIsNotPublished`: P → Q → A with P nondeterministic (red without the skip). In the harness: chainTwoConsumers, seed 0, "stale key: Q published". |
| An adopted winner changes the bytes after `differed` was decided                                  | fixed (code) | `5650669a5`. The verdict compares what the run links to after publication, an adopted winner's included, with the digest its consumers' keys assumed. No graph test of its own. In the harness: adoptedWinner, seed 0.                                                                                                                                                                               |
| ST31: the flush kind widened by naming another kind; flush on chmod and renames; rename endpoints | fixed (code) | `67953dba9`. A flush-opened file refuses every write and chmod, whatever kind is named. `flush` does not compile for a directory's chmod or renames. A gated rename into another gate's directory is refused. Tests in `store.ST31.stopWaitsForConditionalKinds` (red); the cross-gate refusal has no test of its own.                                                                               |

## The serial executor and ST36

| Finding                                            | Disposition                   | Where and how                                                                                                                                                                                                                                                  |
| -------------------------------------------------- | ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Result slots outlive the fibers they identify      | fixed (code), by construction | `aa5fdca32`. Each task starts and ends with a fresh slot. In the harness, "results taken back from the job" reverted: chainTwoConsumers, seed 0, "results crossed fibers".                                                                                     |
| Abnormal teardown                                  | fixed (code), partly          | `2aeb793a9`. A job ends its own in-flight count on the worker, so cleanup off the scheduler after an abnormal exit does not trip the assertion. A completion addressed to a scheduler that was abandoned meanwhile is event-horizon's teardown; it stays open. |
| `explain` and refused opens keep the layout lock   | fixed (code)                  | `879f7140c`. A refusal after the take releases the lock, and `finish` closes explain's store. Test in `store.ST32.oneTree`: after both openers refuse, another process takes the lock exclusively (red). Explain's close has no test of its own.               |
| runWhole's yield loop and I/O progress             | fixed (code); not reproduced  | `23eaf5cc6`. It waits on a 1 ms ring timer. Test `blockingPool.runWhole.fullQueueLetsIoComplete`. It is not red with the bare yield, because on this scheduler the run loop polls the ring between yields; the test guards the property.                       |
| The openers and probeClock run before the executor | fixed (code), by construction | `aa5fdca32`. The executor starts first, and the open is its first job.                                                                                                                                                                                         |
| A FIFO owner file stalls the worker                | fixed (code)                  | `cfa508175`. Owner files are opened regular-only (VFO12). Test `store.owners.probeNeverWaitsOnAFifo`, on the real file system (red: it waits).                                                                                                                 |
| The evidence lock at finalization (minor)          | fixed (code), by construction | `a15eddf84`. Reads go through the lock, and a copy is sorted and exported, so `factSeen` stays valid.                                                                                                                                                          |

## BGS5 materialization's majors

| Finding                                         | Disposition  | Where and how                                                                                               |
| ----------------------------------------------- | ------------ | ----------------------------------------------------------------------------------------------------------- |
| A throwing maker wakes its waiters with success | fixed (code) | `5650669a5`. It sets a failure as it unwinds. In the harness, with the fix reverted: throwingMaker, seed 0. |
| A maker succeeds without a required output      | fixed (code) | `5650669a5`. Its outputs are checked against the declaration, as on the ordinary path. No test of its own.  |

## ST31, replacement, lookup and collection

| Finding                                                          | Disposition                     | Where and how                                                                                                                                                                                                                                                                                         |
| ---------------------------------------------------------------- | ------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Caller-directory refusal ignores a failed stat                   | fixed (code)                    | `23fe85cf3`. A fixed directory whose stat fails, other than absent, refuses. Test in `store.ST31.callerDirectoryIsTheCallers` (red).                                                                                                                                                                  |
| Record-only replacement: "superseded" after an absent inspection | fixed (code)                    | `348cec018`. A decisive absence under the mark settles the digest record. Test in `store.ST18.failedMoveAbortsTheReplacement`: `results/` failing to open once (red: the record stayed).                                                                                                              |
| Lookup certifies absence on a parent-walk `ENOENT`               | fixed (code)                    | `7fb0d205f`. The key is stat-ed at an opened `results/` (`keyStat`). A parent that cannot be opened is an unknown, and an unreadable first stat closes the digest fallback. Test in `store.ST16.readOnlyFinalCheck` (red: absent).                                                                    |
| Eviction walks a link whose stat failed                          | fixed (code)                    | `a77a62aad`. Such a name is left unmeasured, the listing incomplete. Test in `store.ST19.everyOutcomeEndsWithTheFinalCheck` (red: its target pinned).                                                                                                                                                 |
| The future-format pin                                            | fixed in part; declined in part | `e22b623eb`. A pin needs the change time it names; an entry without one is not moved. Declined, as ST18 states: within one timestamp tick a pin narrows the move without proving the object. An entry substituted there is one no hold protects, because the scan still skips any held or marked key. |
| Failure digest preferred by `recordedResult`                     | fixed (code)                    | `5f0b2eb8f`. Only a success's record serves. No test of its own: no graph test builds two candidates.                                                                                                                                                                                                 |
| `lookedUp` on a corrupt return                                   | fixed (code)                    | `5f0b2eb8f`. A corrupt return sets the lookup's own generation, or pin, again. Test in `store.BGS13.readBlobPinsItsGeneration` (red).                                                                                                                                                                 |
| The read-only `owners/` reopen; EIO as absence                   | fixed (code)                    | `f04be767e`. Absent only on the name's own `notFound`, and the kept `owners/` must be in the tree and itself. Test in `store.ST32.oneTree` (red).                                                                                                                                                     |
| Owner close: an EIO succeeds silently                            | fixed (code); window open       | `681d6830e`. A failed identity stat is close's first error. Test in `store.owners.ST3.registerAndProbe` (red). A substitution between the stat and the unlink stays open: no primitive unlinks by identity.                                                                                           |
| walkAll's path semantics (a leading slash, `..`)                 | fixed (code)                    | `67980d126`. The whole path is checked first. Tests (red).                                                                                                                                                                                                                                            |
| The empty leased key; a record-only own word                     | declined                        | As in review 22. Codex agrees an empty key holds no generation path. A digest record hands out no path, so no word covers one.                                                                                                                                                                        |
| Read-side reentry wording                                        | fixed (spec)                    | `67980d126`. ST31 says changes refuse reentry, and a read's is the caller's precondition.                                                                                                                                                                                                             |
| Minor: refusal diagnostics                                       | fixed (code)                    | `9def53728`. Every refusal sets a reason. Test in `store.ST32.oneTree` (red).                                                                                                                                                                                                                         |
| Minor: a failed later lease listing reads as `held`              | open                            | Reporting only; the conservative outcome stands.                                                                                                                                                                                                                                                      |

## The coordination core and the interleaving harness

- **`dfa34efa7`, a behaviour-preserving extraction.** `sparkles.build_graph.coordination` holds:
  - `materialize` (BGS5): the shared `making` set, the wait, the verdict committed once, its propagation through recursion, the stale-key skip, and the effective digest after publication;
  - `runStoreOp` (ST36): each operation as one executor job, with its caller's own results and forced rehash.

  The run supplies only the I/O. There were no test changes, and the full check was green at that commit.

- **`d733aedbf`:** `TestSched` takes a seeded `choose` and records `picked`, so a schedule replays.
- **`076ca57c8`:** the harness drives that production code under the chooser.
  - **Choice points:** every pick of the next ready task. A task offers one at each store job (queued to an executor task that runs one at a time, its caller parked until it ends), around `make`, inside `publish` between moving the outputs to staging and linking them, and at every wait.
  - **Invariants:**
    - every consumer ends;
    - none reads a producer that is in staging or only recorded;
    - no stale key is published;
    - each consumer gets its producers' verdict;
    - no two store operations run at once;
    - results never cross fibers.
  - **Distinct schedules from 2000 seeds per case:** chain 21, twoConsumers 1773, chainTwoConsumers 1781, throwingMaker 1494, adoptedWinner 1773.
  - **Red evidence:** the harness catches each fix reverted in the core at seed 0, as the rows above say. Review 22's blockers 1 and 3 are the executor's configuration (one worker, no inline fallback), outside the core. `build_graph.execute.storeOperationsAreSerial` covers the run's real executor.
  - **Not modelled:** the real executor thread, processes, file systems and the ring.

## Tests

At this response's commit:

- `dub test :store`: 149 passed; its 2 `@slow` tests pass (4 minutes).
- `:base` 1129 (4 skipped), `:event-horizon-sys` 40, `:event-horizon` 365
  (4 skipped), `:build-graph` 84 (1 skipped: `/dev/shm` is a 32-bit tmpfs
  here, refused by ST32) with the harness, `:repo-stats` 4.
- `:ci` 404; graph oracles 17 (11 steps) and 7 (7 steps) pass. The first
  full run failed them: the harness's declarations were public in a
  `version (unittest)` module, which BGV4 refuses; they are private now
  (a fixup of `076ca57c8`).
- Not run: other packages, `ci commits build-each`, macOS, FreeBSD and
  Windows.
