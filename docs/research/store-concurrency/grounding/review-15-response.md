# Response to reviews 15

How the revision answers [codex's review 15](./review-15-codex.md) and the
[independent Claude review 15](./review-15-claude.md), both of `3cbf33e02`.
Each schedule was traced against the text or the code before it was
accepted. The torn-read claim was checked against Linux `7d2a07b76933`:
`filemap_read` reads `i_size` and then copies the page with no read barrier
between them (`mm/filemap.c:2562`).

Neither review found a blocker. Every finding is accepted. Three needed new
rules (the journal-parse cache, a journal whose header failed, and the
digest record's flush order). The rest correct the replay oracle, close
smaller gaps in the specification, and narrow what the
[three-view argument](./correctness-three-views.md) claims.

## Codex

| #     | Finding (short)                                                                            | Disposition               | Where and how                                                                                                                                                                                                                                                                                             |
| ----- | ------------------------------------------------------------------------------------------ | ------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1     | A chosen rename loses both names                                                           | fixed (code)              | Fixup to VFM8: every kept move, chosen or durable, keeps what makes its destination reachable. Test `vfs.mem.VFM8.keptMoveKeepsItsDestination`, failing before.                                                                                                                                           |
| 2     | Two missing ancestors make replay refuse `keepNone`                                        | fixed (code)              | Fixup to VFM8: a change kept only because another needs it also keeps what makes its destination reachable, recursively. Test `vfs.mem.VFM8.durableMoveKeepsEveryMissingAncestor`, failing before.                                                                                                        |
| 3     | A later kept link is no proof of reachability; arena exhaustion                            | fixed (code)              | Follows from 1 and 2: every later link of an existing node is a move, which now reaches. An exhausted target is reported (`crashImageRefusal == arena`), never asserted. Tests `vfs.mem.VFM8.keptMovesIntoUnreachableDirectoriesTakeNoNode` and `vfs.mem.VFM8.exhaustedTargetIsReported`, failing before. |
| 4     | A digest record outlives an unflushed install, then serves a generation condemned after it | fixed                     | ST21: an eviction flushes `results/` before writing the digest record, so the record is never durable while the install it describes is not. The argument's I8 drops the contrary crash premise; §6's ST23 row adds codex's schedule.                                                                     |
| 5     | Another thread can wait through the publisher's own description                            | fixed                     | ST8: the description is the publication's alone, handed to nothing else and waited on by no other code until its flush returns. §6's ST8 row pairs a shared waiter (precondition broken) with the independent one.                                                                                        |
| 6     | BGS6's length prefixes are themselves ambiguous                                            | fixed                     | BGS6 defines the bytes: a kind byte, a 64-bit little-endian path length, the path, and for a file an execute byte, a 64-bit little-endian size and the 32-byte digest, with a test vector. §6's ST16 row adds codex's colliding pair.                                                                     |
| 7     | T8's premises do not give the bound                                                        | fixed (argument)          | T8: the bound needs bytes an eviction may move (no live hold, past BGS5's age protection), and passes keep coming; a condemned generation leaves at a collection allowed to move its inspection outcome.                                                                                                  |
| minor | T2 orders overlapping calls by `≺`                                                         | fixed (argument and §5)   | T2 and §5 use points inside the calls: H2's end, H3's observation, M3's effect, M4's start.                                                                                                                                                                                                               |
| minor | T6's last cases overclaim                                                                  | fixed (argument)          | A certificate naming a replaced token authorizes nothing whenever written; deferrals are unbounded in count, ended by X; a crash between the token's rename and its flush keeps X's entry, so prunes wait for garbage collection.                                                                         |
| minor | DB4 and DB2 too broad                                                                      | fixed (spec and argument) | ST14: whatever waits for an owner's operations must not hold a lock they need. DB2: adoption only on a `hit`.                                                                                                                                                                                             |
| minor | Invariant scopes; T5's precedence; I8(b)'s identity                                        | fixed (argument)          | I5 within one locked layout; I6 says trash cleanup makes directories writable; T5 notes ST16's precedence; I8(b) says the previous record file never survives, though the name may hold a new one.                                                                                                        |
| minor | §7 omits ST36's exclusions that hold even with a marker page                               | fixed (argument)          | §7 lists the in-operation fork, `vfork`/`CLONE_VM` and `CLONE_FILES` obligations apart from the marker. T7's reclamation is qualified by T8's premises.                                                                                                                                                   |
| minor | Replay re-asks `keep` and `fate` on restart                                                | fixed (code)              | Choices are made once per image. Test `vfs.mem.VFM8.choicesAreMadeOnce`, failing before.                                                                                                                                                                                                                  |

## Claude

| #      | Finding (short)                                                                                                | Disposition              | Where and how                                                                                                                                                                                                                                                                                                                                          |
| ------ | -------------------------------------------------------------------------------------------------------------- | ------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| M1     | The parse cache can keep a torn line and hide a hold                                                           | fixed                    | ST12: a complete line of an unknown form makes the journal unreadable on that reading (a hold on every key), since it may be a torn read; a torn line holds only its own bytes and zeros, so it never names another key. ST13: the cache never advances past such a line. T2's first case says so. §6's ST12 row.                                      |
| M2     | A journal whose header failed holds every key for its owner's life                                             | fixed                    | ST12: a journal with no complete first line holds nothing (no `H` line completes before the header) and is not cached; its owner may remove it. A complete malformed header still holds every key, and lasting damage costs space until the owner releases or dies.                                                                                    |
| 1      | Holds are overstated                                                                                           | fixed                    | Contract items 2 and 6, §1's "Hold" and the argument's S1: a hold protects once its check passed.                                                                                                                                                                                                                                                      |
| 2      | §5 case 2 mis-stated                                                                                           | fixed                    | §5: M1 completed before H2 started; the chain uses observation points.                                                                                                                                                                                                                                                                                 |
| 3      | T5's holder case is circular                                                                                   | fixed (argument)         | T5 argues from H3's observation, I5 and I7.                                                                                                                                                                                                                                                                                                            |
| 4      | S3 broader than T4                                                                                             | fixed (argument)         | S3 covers a borrow, and a holder's consumer while its owner lives.                                                                                                                                                                                                                                                                                     |
| 5      | An own-owner removal races an in-flight hand-off                                                               | fixed                    | ST18: an owner counts, per key, its acquisitions that handed a result out; a removal or replacement reads the count before waiting and once the exclusion holds, and skips when it moved. BGS7 says so. §6's ST18 row.                                                                                                                                 |
| 6      | The trusted base leaves out the in-operation fork                                                              | fixed (argument)         | As codex's minor above.                                                                                                                                                                                                                                                                                                                                |
| 7      | Creating in a removed `leases/<key>/` is an unstated assumption                                                | fixed                    | ST33: entries are created by their path relative to `leases/`, so a removed directory gives `ENOENT`; no assumption is needed.                                                                                                                                                                                                                         |
| 8      | "Durable" undefined for a layout another process created                                                       | fixed                    | ST31: every writable opener flushes `v<N>/`, its fixed directories and the top directory once before counting them durable.                                                                                                                                                                                                                            |
| 9      | Contract item 3 and ST4 disagree                                                                               | fixed                    | Item 3 requires the owner file to exist too.                                                                                                                                                                                                                                                                                                           |
| 10     | BGS7, BGS13 and ST18 mismatches                                                                                | fixed                    | BGS7 carries ST18's conditions; BGS13 waits on a mark as on a lease; ST18's replacement order lists the flush and second inspection before removing a condemnation.                                                                                                                                                                                    |
| replay | A chosen rename loses both names; arena asserts; quadratic bytes; symlink target separate; over-approximations | fixed (code), documented | The first is codex's 1. Exhaustion is reported. Landed contents grow by doubling (test `vfs.mem.VFM8.appendsTakeLinearBytes`, failing before). A link's target is one change with it (test `vfs.mem.VFM8.symlinkIsOneChange`, failing before). VFM8 names the remaining over-approximations, which can only fail a test a real file system would pass. |

## The replay rule

The two reviews, and reviews 12–14 before them, kept finding dependency
cases the replay missed. The replay now follows one rule rather than a list
of cases: a kept change, durable or chosen, keeps the earlier changes it
depends on, whole, and a kept move, or a change kept for another, keeps what
makes its destination reachable. The one exception is the conservative
rule the store relies on: a new entry may land in a directory whose own
entry was never flushed, and be lost. The test `vfs.mem.VFM8.inconsistentSubsetRefused`
became `keptChangeKeepsItsPredecessor`: that subset now builds, with the
change that freed the name.

## Tests

- `dub test :base`: 1122 passed, 4 skipped (seven new tests; one renamed
  and revised).
- `dub test :store`: 26 passed.
- Six new tests were run on `dd46813d3`, the code before the fix, with
  only the tests added in a scratch worktree, and failed as described
  above. The seventh, `exhaustedTargetIsReported`, did not compile there
  (the refusal reason is new).
- Not run: other packages, `ci commits build-each`, macOS, FreeBSD and
  Windows.

## What stays open

- D65 waits for the owner.
- §8 question 5 waits for D3's measurement.
- Layout 7: the owner approved implementation; the plan is
  [layout-7-plan.md](./layout-7-plan.md), and code starts after the
  rebase onto #797.
