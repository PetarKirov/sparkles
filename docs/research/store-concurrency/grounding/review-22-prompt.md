# Review 22 prompt (codex)

The prompt given to `codex exec` for [review 22](./review-22-codex.md), verbatim.

---

Please do a rigorous correctness review of the latest fixes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r22, a detached checkout of commit 43b80e49f. `git diff 00f047ddc 43b80e49f` shows everything since your review 21 (docs/research/store-concurrency/grounding/review-21-codex.md); the answers are in docs/research/store-concurrency/grounding/review-21-response.md.

What to review, against the code and the specification (docs/specs/store/memory-model.md, the build graph's docs/specs/build-primitives/build-graph/SPEC.md):

1. ST31's gate (libs/store/src/sparkles/store/gated.d and its uses). Check specifically:
   - Can any mutation of the file system still reach the VFS without going through the wrapper's admission, including through files opened under an exempt kind, `RawView`, `moveIn`, and helpers generic over the handle type?
   - Can a durable change land after `Gate.stop()` has returned, for every kind, including `fixed` and `journal` now admitted under the lock, and a stop from inside a primitive (`Stop.deferred`)?
   - Is the reentry refusal (same store only) and the callback model ST31 now states sound and sufficient?
   - Do store.ST31.noRawHandle, noOperationInsideAPrimitive and stopWaitsForConditionalKinds establish the properties, or would a broken implementation pass them?
2. The blocking-pool offload (commit 7d263c974 and its tests): every store operation the build graph runs on a scheduler fiber runs whole as one job (`ActionDriver.viaPool`, event-horizon's `offloadBlocking`, `Store.takeResults`/`putResults`). Check:
   - Is any store call on a fiber left inline? Does each job carry back every per-thread result its caller reads (both stores', `note`, the publication flags, lookup outcomes, `lastOpenRefusal`)?
   - Does anything the store keeps per thread (ST36: reentry stack, refusal state, fork guard, results) break when consecutive operations of one fiber run on different pool workers, or when two fibers' operations run on one worker?
   - Can a fiber be resumed, cancelled or unwound before its job ends (blocking_pool.d's `submit`, the cancellation tests), and does `offloadBlocking`'s inline fallback (pool full, not on a scheduler) keep the same guarantees?
   - Exceptions thrown inside a job: are they carried back and rethrown without losing the per-thread results?
3. For each of your review-21 findings: is it closed, partly closed, or not closed, and why? Two are declined or left open in the response (cross-store reentry answered by specification; separating opener, maintenance and caller-output authority deferred to the fiber-native revision). Judge whether each disposition is acceptable.
4. The new code this round beyond ST31 and the offload: removal's single mark scan, eviction through one opened directory and wrong-kind entries, record-only settlement's hold scan, the lost blob's reliances, per-candidate declaration checks, recount completeness, cleanup by ST19's absent, byte-identical borrows and verification of `out/`, the record-stat error, the grammar, the protocol-directory link check, the lock probe's identity check, explain's observations and end borrow, refusal diagnostics, publication results cleared before admission, the macOS random source, and the spec changes (ST18 pin, ST19, ST26, ST31, BGS12's trust statement, VFB11).
5. The new and changed tests: would each pass on broken code, and what do they miss?

Out of scope: BGS6's canonical output digest, BGA7's diagnostics and BGA9/BGA13's code (milestone 10), and the block-cloning work on another branch, except where implemented code here contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 43b80e49f), and a fix. Say what you checked and found correct, and what you could not verify.
