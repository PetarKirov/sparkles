# Review 25 prompt

The prompt given to `codex exec` and to `agy -p` for review 25 ([codex](./review-25-codex.md), [agy](./review-25-agy.md)), verbatim.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r25, a detached checkout of abb1ebeb2, the tip of a block-cloning branch stacked on this branch's e795e0e1d. The previous review is docs/research/store-concurrency/grounding/review-24-codex.md (of caa38816b, before a rebase); the answers are in review-24-response.md beside it, which names each commit. `git log --oneline 071e5183f..e795e0e1d` lists this branch's answers; `git log --oneline e795e0e1d..abb1ebeb2` the block-cloning branch, whose last three commits answer review 24 too.

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md, docs/specs/event-horizon/SPEC.md §13.8):

1. For each finding of review 24: closed, partly closed, or not closed, and why. Judge the dispositions marked stated, declined, partly, planned and open.
2. The new code: the consumer's key check (`keyHolds` in libs/build-graph/src/sparkles/build_graph/coordination.d and its use before a hit in execute.d); the per-lookup probes and per-fiber quiet count; the read epoch; adoption of a failed winner; forget-key; the overflow lane of BlockingPool.runWhole (libs/event-horizon/src/sparkles/event_horizon/blocking_pool.d); finish's cleanup guards; the store's record() and lookup evidence, the condemned lookup's identity, owner close, the writable open's tree check before registration, the eviction pin and listing, the signal rename's ends; the block-cloning branch's failure hook and outputs comparison (seal's allRecorded).
3. The interleaving harness (coordination_harness.d): what it now represents (consumer keys at choice points, hits, failure reporting) and what it still does not.
4. New hazards the fixes introduced: a consumer that misses because its key moved, the overflow lane's ordering and shutdown, the cleanup guards when a store job throws, seal's top-level exemption.
5. The new and changed tests: would each fail on the bug it names, and what do they miss?

Out of scope: BGA7's diagnostics, BGA9/BGA13's code and BGS6's canonical output digest and directory entries (milestone 10), except where implemented code contradicts them; and the base.sync mutex, which is reviewed apart.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at abb1ebeb2), and a fix. Say what you checked and found correct, and what you could not verify.
