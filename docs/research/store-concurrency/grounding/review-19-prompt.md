# Review 19 prompt (codex)

The prompt given to `codex exec` for [review 19](./review-19-codex.md), verbatim.

---

Please do a rigorous correctness review of the latest fixes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r19, a detached checkout of commit a86d7011c. `git diff 1e406b20e a86d7011c` shows everything since your review 18 (docs/research/store-concurrency/grounding/review-18-codex.md); the answers are in docs/research/store-concurrency/grounding/review-18-response.md.

What to review, against the code and the specification (docs/specs/store/memory-model.md, the build graph's docs/specs/build-primitives/build-graph/SPEC.md):

1. For each of your 21 review-18 findings and your notes on the tests: is it closed, partly closed, or not closed, and why?
2. Explicitly, these fixes, which carry the most weight:
   - the fail-stop: `durably()` and `stopDurable` in libs/store/src/sparkles/store/store.d. Is every durable change routed through it? Can a durable change still fall after a stop, or can the lock deadlock (a flush or a stop reached while it is held)?
   - `inspect()` (the typed ST19 inspection): links, condemnation order, the final identity check; and every collector's policy on its outcomes.
   - the repair's positive evidence (publish's `repairs`, trashExistingForReplace's decide) and the build graph's repair candidates (repairsOf, publishRun).
   - removal over the union of results/ and records/ (`remove`, `removeRecordOnly`).
   - the build graph's ST18 word (usedByOthers, publishRun, the determinism check).
3. The new tests: build_graph.execute.ST18.sharedKeyWithholdsTheWord, build_graph.execute.BGS2.unflushedOutputFailsTheAction, build_graph.execute.ST26.runsRecordTheirUses in libs/build-graph/src/sparkles/build_graph/execute.d, and the store tests added this round (store.ST31.noInstallAfterAFailedFlush, store.ST19.inspectionFollowsNoLink, store.BGS7.removalRereadsUnderItsMark, store.ST18.failedMoveAbortsTheReplacement, and the others review-18-response.md names). Would each pass on broken code? What do they miss?

Out of scope: ST32 (milestone 9), and BGS6's canonical output digest, BGA7's diagnostics and BGA9/BGA13's code (milestone 10), except where implemented code contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at a86d7011c), and a fix. Say what you checked and found correct, and what you could not verify.
