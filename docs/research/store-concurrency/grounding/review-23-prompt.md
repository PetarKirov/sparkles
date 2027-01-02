# Review 23 prompt (codex)

The prompt given to `codex exec` for [review 23](./review-23-codex.md), verbatim.

---

Please do a rigorous correctness review of the latest fixes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r23, a detached checkout of commit 189637954. `git diff 43b80e49f 189637954` shows everything since your review 22 (docs/research/store-concurrency/grounding/review-22-codex.md); the answers are in docs/research/store-concurrency/grounding/review-22-response.md.

What to review, against the code and the specification (docs/specs/store/memory-model.md, the build graph's docs/specs/build-primitives/build-graph/SPEC.md):

1. The serial store executor (libs/build-graph/src/sparkles/build_graph/execute.d: StoreExecutor, viaPool, resultsOf, startExecutor/stopExecutor; event-horizon's BlockingPool.runWhole and submit's pin refusal). Check:
   - Is every store call made on a scheduler fiber now an executor job, and does nothing run a store operation inline on a scheduler? Are there store calls off a scheduler that can run while the executor has a job (the inFlight assertion), on any path the graph takes (opening, finish, explain, the whole-run path, the sampler)?
   - Per-fiber result slots: keyed by the fiber context's address. Can a slot be read by the wrong fiber, survive into a later fiber at the same address with stale state that matters, or be lost on a throw? Is every graph read of store results taken from the slot?
   - The forced rehash and sampling now set inside jobs: can any lookup see another's rate?
   - Can the single worker deadlock: a job waiting on something only another job or a parked fiber can provide (a store wait on a release, the serving lock in wordFor, the evidence lock, a test hook)?
   - The evidence lock: every reader and writer of facts/factSeen/spoiledBy, and no recursion on it.
   - runWhole's yield loop on a full queue: can it spin forever or starve?
2. BGS5's `making`: every consumer of a producer being made waits for it and gets the same verdict; failure paths set `why`; nested materialization; the `done` event always set.
3. For each of your review-22 findings: closed, partly closed, or not closed, and why. Judge the declined ones (empty leased key, future-format pin) and the open ones.
4. The other new code: flush narrowing, removeSealed, owner close identity, results/ opened for absence, the hit's re-asserted results, explain parity and digest-candidate checks, layout/owners link refusal, eviction of links, the borrow's moved() final check, verification's inconclusive reads, per-component walkAll, writeFileAtomic's kinds, the caller-directory refusal, vfs.d's Darwin definition, and the spec changes (ST31's callback model, ST36's executor).
5. The new and changed tests: would each pass on broken code, and what do they miss?

Out of scope: BGS6's canonical output digest, BGA7's diagnostics and BGA9/BGA13's code (milestone 10), and the block-cloning work on another branch, except where implemented code here contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 189637954), and a fix. Say what you checked and found correct, and what you could not verify.
