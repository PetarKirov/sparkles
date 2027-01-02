# Response to reviews 16

How the revision answers the two reviews of round 16:

- the [independent Claude review 16](./review-16-claude.md), of `9b9150c91`
  (`7ba9ca837` after the rebase onto `main`);
- [codex's review 16](./review-16-codex.md), of `62cd35a12`, which also
  judged how the Claude review was answered.

Each schedule was traced against the text or the code before it was
accepted. Every code fix has a test that failed before it.

Codex found one blocker, in ST18's hand-off count. It also applied to the
layout-7 code written meanwhile, and is fixed in both. The rest are fixes to
the crash-image replay, a qualification of the build graph's invariant 5,
the observation rules for BGA9's out-of-memory check, and narrower claims
in the specification and the
[three-view argument](./correctness-three-views.md). No finding is rejected.

## Claude

Answered before codex's run, in `9a44cb915`, `4e421f58c` and `f10399e17`
(`89570b1e5`, `9de47f8ee` and `63023c83a` before the rebase). Codex judged
each answer; its view is in the last column.

| #   | Finding (short)                                                            | Disposition               | Where and how                                                                                                                        | Codex on the answer                                     |
| --- | -------------------------------------------------------------------------- | ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------- |
| 1   | Rename within a directory, unlink, rmdir: `keepNone` refused               | fixed (code)              | VFM8: a removal keeps the rename that gave the entry its name. Test `vfs.mem.VFM8.removalKeepsTheRenameThatNamedIt`, failing before. | closed for the trace; codex's finding 3 extends it      |
| 2   | Multi-directory tree edits are more durable than a real file system        | documented                | VFM8 names the limit and sends a test acting out a participant to the backend calls.                                                 | closed; codex's finding 10 corrects `writeFile`'s claim |
| 3   | No tail-only writeback image                                               | documented                | VFM8 names the limit.                                                                                                                | closed                                                  |
| 4   | Release waits on a publication whose adoption starts a blocked acquisition | fixed                     | BGS3: adoption runs under the publication's own acquisition.                                                                         | closed; codex's finding 8 narrows DB4                   |
| 5   | T5's holder step does not follow from I5                                   | fixed (argument)          | T5 cites ST23's finder.                                                                                                              | closed                                                  |
| 6   | S6 claims more than T6                                                     | fixed (argument)          | S6 speaks of scans that began before the change.                                                                                     | closed; codex's finding 9 pins the observation point    |
| 7   | BGS5 restates the prune skip without its order                             | fixed                     | BGS5 gives ST21's order.                                                                                                             | closed                                                  |
| 8   | Proof housekeeping                                                         | fixed (argument), in part | The preamble and S1. The single-effect-point sentence stayed, and is fixed now (codex's finding 7).                                  | partly closed, now closed                               |

## Codex

| #   | Finding (short)                                                     | Disposition                  | Where and how                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| --- | ------------------------------------------------------------------- | ---------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | ST18: a hand-off before the first count read is missed              | fixed (spec, code, argument) | ST18: the caller's word carries the owner's hand-off count for the key, read when the word was given; the removal or replacement reads it again under its exclusion and skips when it differs; with no word, its owner's holds count. Code: `Store.handOffCount`, `remove(..., word)` and `publish(..., word)` (`3563ee2ab`); the build graph's replacement gives its word at the publish. T2 and T4 argue the new rule. Test `store.ST18.wordCarriesTheCount` hands out between the word and the removal with no wait. |
| 2   | A durable rename brings back a symlink without its target           | fixed (code)                 | Making a symbolic link in an image writes its target from its creation change, whole, kept or not. Test `vfs.mem.VFM8.durableRenameKeepsTheLinksTarget`, failing before.                                                                                                                                                                                                                                                                                                                                                |
| 3   | A selected unlink under a missing parent is dropped                 | fixed (code)                 | An unlink whose directory is not in the image still checks its node: linked elsewhere, it forces the change that put it at that name, recursively. Test `vfs.mem.VFM8.removalUnderAMissingParentKeepsItsLinks`, failing before.                                                                                                                                                                                                                                                                                         |
| 4   | BGA9's residue contradicts invariant 5                              | fixed (spec)                 | Invariant 5 names BGA9's one residue (a failure whose cause left no trace `ci` can see) as its exception; D65 says so. BGA9 was since rewritten as the owner's allowlist (D65, decided), which already excludes the signalled, `generate` and `test` cases codex raised.                                                                                                                                                                                                                                                |
| 5   | ST33 asks for a create the portable VFS does not offer              | fixed (spec, code)           | ST33 allows creating through a handle to `leases/<key>/` and then checking that `leases/<key>` still names it, which is codex's proposal (`449417138`); `createInLeases` does it for lease files and marks.                                                                                                                                                                                                                                                                                                             |
| 6   | BGA9's out-of-memory check needs an interval and an unknown outcome | fixed (spec)                 | BGA9: the first read before any process of the action can run, the last after its last process exited; the count is the subtree's and counts kills under any limit (with `memory_localevents` noted); a failed read, or no `memory.events`, is a condition seen.                                                                                                                                                                                                                                                        |
| 7   | ST12's cache argument needs more than A2                            | fixed (spec, argument)       | A2 states the byte-or-zero property of a read overlapping an append, as an assumption of every allowed backend. The proof's §1 no longer says every call takes effect at one point.                                                                                                                                                                                                                                                                                                                                     |
| 8   | A batch admitted key by key can deadlock with a release             | fixed (spec, argument)       | ST11: a batch is one acquisition, admitted once (the code's `leaseAll` and `holdAll` enter the gate once). DB4 claims only the waits these rules govern.                                                                                                                                                                                                                                                                                                                                                                |
| 9   | Summaries promise more than their proofs                            | fixed (spec, argument)       | Contract item 2 and §1's Hold: a late acquisition never uses the moved generation. §5's replacement branch: M1 completes before the replacement's scan, not before H1. T6: the skipper's token read takes effect at its open; the deferral is bounded in neither count nor time. ST25: the collection must be one allowed to move it. Both fork obligation lists give ST36's exclusions whole.                                                                                                                          |
| 10  | VFM8 overstates bytes and tree edits                                | fixed (spec)                 | VFM8: landed bytes are never given back, so a log that writes and removes many files needs an arena for all of them; a tree edit's contents are a change apart from its namespace change.                                                                                                                                                                                                                                                                                                                               |

## Tests

- `dub test :base`: 1127 passed, 4 skipped (the two new replay tests).
- `dub test :store`: 71 passed, at `3563ee2ab`.
- `dub test :build-graph` 75, `:repo-stats` 4, `:ci` 404; graph oracles 17
  and 7 pass.
- Not run: other packages, `ci commits build-each`, macOS, FreeBSD and
  Windows.

## What stays open

- D66, where the failure history is kept, waits for the owner.
- §8 question 5 waits for D3's measurement.
- Layout 7 goes on: milestones 1 and 2 are done, milestone 3 (collection)
  is under way.
