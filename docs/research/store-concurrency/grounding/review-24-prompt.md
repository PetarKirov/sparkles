# Review 24 prompt (codex)

The prompt given to `codex exec` for [review 24](./review-24-codex.md), verbatim.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r24, a detached checkout of commit caa38816b. History was rebased onto a newer main since your review 23; commit 52a343dd3 is the one you reviewed then (it was 189637954). The changes since:

- `git log --oneline 52a343dd3..d0afc447a`: this branch's answers to review 23, the coordination core and its harness, and a blocking-pool fix (the last commit).
- `git log --oneline d0afc447a..caa38816b`: a block-cloning branch stacked on top.
- The rebase onto main merged main's changes into libs/build-graph/src/sparkles/build_graph/execute.d, apps/ci/src/graph_driver.d and the specs.
  Your review 23 is docs/research/store-concurrency/grounding/review-23-codex.md; the answers are in review-23-response.md beside it.

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md):

1. The coordination core (libs/build-graph/src/sparkles/build_graph/coordination.d): is it behaviour-preserving relative to the code it replaced in execute.d at 52a343dd3? Check materialize's making map, the verdict committed once, its propagation through recursion, the stale-key skip, the effective digest after publication, a throwing maker failing its waiters, and runStoreOp's gate.
2. The interleaving harness (coordination_harness.d, and TestSched's choose/picked in libs/event-horizon/src/sparkles/event_horizon/testing.d):
   - Do its choice points cover every park, wake and job boundary that the real run has, so a schedule the real run can take is one the harness can explore?
   - Are the invariants checked strong enough to catch each bug they are claimed to catch?
   - Could a case pass while the property it names is broken?
   - What does it not model that matters?
3. The serial store executor and event-horizon's BlockingPool.runWhole. The last commit on this branch protects runWhole's wait for room, because an interrupted caller's timer ended at once and the fiber spun. Can runWhole still spin, starve, or deadlock? Consider an interrupted caller, shutdown, a pinned caller, and a full mandatory lane.
4. The rebase merges with main: in execute.d and graph_driver.d, did any of main's behaviour get lost or double-applied? Check the manifest refresh (useManifest), probes, link checks (linkUnknown), forgetRecord/hasRecord, and the generator-output declaration (BGS6, the "" and "." tree).
5. The block-cloning branch, only where it touches the coordination core, verdicts, the harness, the executor or the store's ST31 gate.
6. For each of your review-23 findings: closed, partly closed, or not closed, and why. Judge the declined and open ones.
7. The new and changed tests: would each pass on broken code, and what do they miss?

Out of scope: BGA7's diagnostics and BGA9/BGA13's code (milestone 10), except where implemented code here contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at caa38816b), and a fix. Say what you checked and found correct, and what you could not verify.
