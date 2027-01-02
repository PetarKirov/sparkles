# Review 20 prompt (codex)

The prompt given to `codex exec` for [review 20](./review-20-codex.md), verbatim.

---

Please do a rigorous correctness review of the latest fixes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r20, a detached checkout of commit 2a7d653b5. `git diff a86d7011c 2a7d653b5` shows everything since your review 19 (docs/research/store-concurrency/grounding/review-19-codex.md); the answers are in docs/research/store-concurrency/grounding/review-19-response.md.

What to review, against the code and the specification (docs/specs/store/memory-model.md, the build graph's docs/specs/build-primitives/build-graph/SPEC.md):

1. Your three review-19 blockers were each answered by a rule meant to hold by construction. Check specifically that each holds by construction, not only on the paths its tests take:
   - ST31's gate. Every durable change in the store's modules (libs/store/src/sparkles/store/*.d) passes through `durably()`, or carries a `// ST31 exempt(<kind>)` tag naming a kind in ST31's table of exempt kinds. The test store.ST31.everyDurableChangeIsGated audits this. Check the gated sites, and also every exempt site: is each tag's kind true of that call, and is the kind truly one ST31 permits a stopped owner (or no owner)? Can the audit miss a mutating call: an operation its pattern does not match, a helper defined outside the scanned modules, a call through a delegate? Is `durably()`'s re-entry refusal and its stop-from-inside handling sound, and is the file sync really outside its lock everywhere?
   - The build graph's ST18 registration point, `mayServe` and `wordFor` in libs/build-graph/src/sparkles/build_graph/execute.d. Does every path that can hand a key's path to a task call `mayServe` before the hand-off: lookups, every publication (cold, adopted winner, materialized producer, replacement), the whole-run path, the determinism check, `explain`? Is the word read under the same lock as the check, and can a hand-off still escape the count?
   - Removal's per-key decision under its mark (`remove` in store.d, and ST21's outcome table). Is the selection made only under the mark? Does every key end in exactly one reported outcome? Does each row of the table match the code and have a test (store.BGS7.removalOutcomeTable)?
2. For each of your other 18 review-19 findings, and your notes on the tests: is it closed, partly closed, or not closed, and why? The response defers some of the test notes to milestone 10 and says why; judge whether that is acceptable.
3. The new code this round, beyond those three rules: the `chmod` right (libs/base/src/sparkles/base/vfs), the tmpfs kernel-default read (libs/event-horizon-sys/src/sparkles/event_horizon/sys/vfs.d), the pinned identity of an unidentified repair, the refusal set's identity and readiness, the separation of installed, durably installed and handed off, readBlob's pinned directory, eviction's single traversal, and the declaration check at every path.
4. The new and changed tests: would each pass on broken code, and what do they miss?

Out of scope: BGS6's canonical output digest, BGA7's diagnostics and BGA9/BGA13's code (milestone 10), except where implemented code contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 2a7d653b5), and a fix. Say what you checked and found correct, and what you could not verify.
