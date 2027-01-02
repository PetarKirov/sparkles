# Response to review 18

How the revision answers [codex's review 18](./review-18-codex.md) of
`e57811e47`: the answers to its review 17, and layout-7 milestones 7 and 8.

Each schedule was traced against the code before it was accepted. Every
code fix has a test that failed before it, except where a row says
otherwise. No finding is rejected; findings 14 and 21 are answered partly
in the specification.

## Findings

| #   | Finding (short)                                                                   | Disposition        | Where and how                                                                                                                                                                                                                                                                                                                                                                                           |
| --- | --------------------------------------------------------------------------------- | ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | The build graph gives an ST18 word while another task of the run may use the key  | fixed (code)       | `598e672ff`. The graph records which tasks were served each key; a replacement or the determinism check gives its word only while no other task of the run was, and otherwise the owner's holds keep the generation. Test `build_graph.execute.ST18.sharedKeyWithholdsTheWord`: two tasks share one key, the first adopts it, the second is replaced; red with the word given regardless.               |
| 2   | A failed output flush leaves the action successful                                | fixed (code)       | `598e672ff`. Sealing sets `outputsUnflushed()` on a failed file or directory flush; `publishRun` fails the action (BGS2). Tests `store.ST8.publicationSeals` (the flag) and `build_graph.execute.BGS2.unflushedOutputFailsTheAction` (the graph fails the action; a `@serial` test, through a seam in `seal`); red without the fix.                                                                     |
| 3   | The fail-stop does not gate the next durable change                               | fixed (code)       | `598e672ff`. Every durable change (install, move, staged rename, condemnation and its removal, `retiring/` entry, token, certificate, trash deletion, record drop) runs through `durably()`: its check and its one syscall under the lock `stopDurable` takes to set the flag. A replacement whose post-move flush stopped the owner installs nothing. Test `store.ST31.noInstallAfterAFailedFlush`.    |
| 4   | The inspection follows a link a lookup rejects                                    | fixed (code)       | `598e672ff`. `inspect` checks every component for a link, lists condemnations after the outputs, and ends with the key still naming its pinned directory. Test `store.ST19.inspectionFollowsNoLink`, under the graph's `beneath` policy.                                                                                                                                                                |
| 5   | Repair keeps one candidate and moves without evidence                             | fixed (code)       | `5422cfbd4`. Every corrupt candidate is kept and the produced key's repaired; under the mark a repair moves only the generation found corrupt (or an unreadable one when none was identified), never one in another format. Test `store.BGS6.repairMovesOnlyItsGeneration` extended.                                                                                                                    |
| 6   | Removal races between its listings and its selector                               | fixed (code)       | `5422cfbd4`. Removal decides each key of `results/` ∪ `records/` once; a record-only key under its mark, reread and reselected there; unreadable records and inconclusive inspections are reported. Test `store.BGS7.removalRereadsUnderItsMark`.                                                                                                                                                       |
| 7   | A replacement conflates its outcomes                                              | fixed (code)       | `fc10a31e6`. A failed move stops at the pre-move abort (no adoption, no hand-off, outputs back); after a move an unreadable mark listing stops the install; a mark or `retiring/` entry not removed is reported. Test `store.ST18.failedMoveAbortsTheReplacement`. The absent-key replacement remains a plain publication.                                                                              |
| 8   | Declared-output checks are one-way, and an unreadable output is dropped           | fixed (code)       | `220299ac3`. `outputsOf` reports what it could not read and the action fails; a hit or digest record serves only when its outputs are exactly the declared ones. Test: a step of `build_graph.execute.storeEdgeCases`.                                                                                                                                                                                  |
| 9   | The record stays writable; an unknown link count passes                           | fixed (code)       | `52233da12`. The record is sealed (0444, flushed); sealing requires a reported link count of one. Test `store.ST8.publicationSeals` checks the record's mode.                                                                                                                                                                                                                                           |
| 10  | A read-only output fails sealing; chmod failure stops the owner                   | fixed (code)       | `987b98c59`. Outputs are opened for reading (POSIX `fsync` and `fchmod` need no write access; `File` now allows both); a directory chmod failure refuses the publication; outputs given back with a directory still read-only are reported. Test `store.ST8.readOnlyOutputPublishes` on the real backend.                                                                                               |
| 11  | A failed link skips the install's flush and signal; `owners/` not flushed at open | fixed (code)       | `4aed4a61a`. Flush and `eviction-due` right after the install, before the link; failures reported; the opener flushes `owners/`. Test `store.ST31.installBookkeepingBeforeTheLink`.                                                                                                                                                                                                                     |
| 12  | The claim swallows a fresh condemnation's signal                                  | fixed (code)       | `15ee37d2b`. The claim comes before the condemned pass; a dead claim not renamed back stays; failed listings and marks count as work left; condemnations clear only after an `absent` inspection. Test `store.ST10.claimBeforeTheCondemnedPass`.                                                                                                                                                        |
| 13  | A damaged generation falls out of the bound                                       | fixed (code)       | `c96635997`. A generation whose record is missing, malformed or unreadable is a candidate charged its tree; a partial listing leaves the store due. Test `store.BGS5.damagedGenerationCounts`.                                                                                                                                                                                                          |
| 14  | Staging incomplete; prune's two observations do not overlap                       | fixed (code, spec) | `93c7231ea`. Whole-run records and `recency.log` are staged; `stagedWrite` flushes the destination. ST21 states the prune's sequential observations: a key that moved between them can lose its manifest, an extra miss only. No test of the fast/ sweep race.                                                                                                                                          |
| 15  | macOS reports a weaker flush as success                                           | fixed (code)       | `16dd2f23f`. A refused `F_FULLFSYNC` fails the flush. Not run on macOS.                                                                                                                                                                                                                                                                                                                                 |
| 16  | Blob reads and read-only verification are not pinned                              | fixed (code)       | `be284d5ed`. `readBlob` requires a blob record's shape and a read-only borrow's final generation, mark and condemnation check; verification reads through one directory handle, which pins the inode. Test `store.BGS13.readBlobPinsItsGeneration`; no test of inode reuse.                                                                                                                             |
| 17  | ST16 precedence and wrong-kind retry                                              | fixed (code)       | `33092be50`. A failed link check is `unreadable`/`inconclusive`; unreadable leases are `busy`; a read-only lookup's final check comes before `corrupt` and `other` and again last for a hit; a wrong kind that turns into a directory retries once; record identities required. The failure-outcome test now requires each fired fault to miss (`MemVfs.faultsFired`). No test of the wrong-kind retry. |
| 18  | Thread state and fibers; handlerless fork; identity bit                           | fixed (code, spec) | `b952fc3bc`. The refusal set records its process and starts afresh in a handlerless child; open requires an identity; ST36 and the proof's obligations say no fiber yields inside a store operation or its callbacks. Test `store.ST36.handlerlessForkReadsRefusals`.                                                                                                                                   |
| 19  | Records the store misreads                                                        | fixed (code)       | `b9a37b880`. Publication refuses a record that does not read back as written; absent paths, the manifest header and preimage framing fixed. Test `store.ST35.everyRecordReadsBack`.                                                                                                                                                                                                                     |
| 20  | Use times and the ST27 fallback                                                   | fixed (code)       | `e2b307f49`. Uses keep the time they were served (`noteUsesAt`); publication dates by its install's change time; a list's lead falls back to it; an adopted blob notes its use. Tests `store.ST26.usesKeepTheirTimes` and `build_graph.execute.ST26.runsRecordTheirUses` (a publication and an adopted hit each write a use line; red without the hit's).                                               |
| 21  | BGA13's short-append framing                                                      | fixed (spec)       | `58ee75ba9`. Each history record ends with a digest of the rest of its line; a reader skips a line whose digest fails. Code is milestone 10's.                                                                                                                                                                                                                                                          |

From the disposition table: review 17's findings 3 (a stale `unidentified`
condemnation vetoing an identified generation), 8 (results keyed by
address) and 24 (lease files in ST6's final scan) are fixed in
`e6b0e8d1b`, with test `store.ST24.unidentifiedNamesNoIdentifiedGeneration`
for the first; 24's wording points are fixed in `58ee75ba9`.

## Notes on the tests

`c074f4bee`. The crash-image test logs from before the store opens, adds
each prefix of the unflushed changes as an image, fails on an exhausted
arena, and checks acknowledged removals and condemnations; it fails when a
condemnation is not flushed. The process-death test checks the survivor's
held generation by id before any reacquisition and after its collection.
The growth test checks the first marker existed.

Open, for milestone 10: the `fast/` sweep race (finding 14), inode reuse
in verification (16), the wrong-kind retry (17), crash-image pairs of
unflushed changes and mixed write fates, and the descriptor identity of
the seal's hash and flush. macOS stays uncovered.

## Tests

At `c074f4bee`:

- `dub test :store`: 134 passed, and its 2 `@slow` tests pass.
- `dub test :base` 1129 (4 skipped), `:event-horizon-sys` 38,
  `:build-graph` 75, `:repo-stats` 4.
- `:ci` 404; graph oracles 17 (11 steps) and 7 (7 steps) pass. The two
  slow tests now take 3 minutes together.
- Not run: other packages, `ci commits build-each`, macOS, FreeBSD and
  Windows.

## What stays open

- Milestone 10: BGS6's canonical output digest, BGA7's diagnostics, BGA9's
  condition 2 and BGA13's history (with this round's framing), and the
  tests listed open above.
- D66 waits for the owner.
