# Review 26 prompt

The prompt given to `codex exec` and to `agy -p` for review 26 ([codex](./review-26-codex.md), [agy](./review-26-agy.md)), verbatim.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r26, a detached checkout of 5179278fe, the tip of a block-cloning branch stacked on this branch's ccaf7f056. The previous review is in two reports, docs/research/store-concurrency/grounding/review-25-codex.md and review-25-agy.md (of abb1ebeb2, before a restack); the answers are in review-25-response.md beside them, which names each commit of this branch by hash and each block-cloning commit by subject. `git log --oneline ea74d8af1..ccaf7f056` lists this branch's answers; `git log --oneline ccaf7f056..5179278fe` the block-cloning branch, whose last commit answers review 25 too.

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md, docs/specs/event-horizon/SPEC.md §13.8):

1. For each finding of review 25, in either report: closed, partly closed, or not closed, and why. Judge the dispositions marked specified and open, and each row that says no test can reach it: is that true, and is the code right without one?
2. The new code: `keyState` in libs/build-graph/src/sparkles/build_graph/coordination.d and its two uses in execute.d; where a producer's libraries are installed (publishRun, Materializer.setDigest); startRecording and digestOf's restart across a reset; forgetKeyReport; closeStores and the drivers' teardown in runActions and the driver's constructor; Store.close's guards; the writable open's checks before any write; entries()'s one listing; the eviction pin's use; Owner.close without identities; the producer-changed miss class; the block-cloning branch's seal (callerOwned, unrecordedIn and the store's use of both).
3. The interleaving harness (coordination_harness.d): its world's truth (`held`), the hitHolds case, the failure-reason oracle, the park in key construction. What does it now represent, and what still not?
4. New hazards the fixes introduced: digestOf's recursion, the teardown's inline close after stopping the executor, the reordered open's refusals, a listing that names no key when results/ cannot be opened, a run's output.log as the only caller-owned name.
5. The new and changed tests: would each fail on the bug it names, and what do they miss?

Out of scope: BGA7's diagnostics, BGA9/BGA13's code and BGS6's canonical output digest and directory entries (milestone 10), except where implemented code contradicts them; and the base.sync mutex, which is reviewed apart.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 5179278fe), and a fix. Say what you checked and found correct, and what you could not verify.
