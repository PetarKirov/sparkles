# Review 21 prompt (codex)

The prompt given to `codex exec` for [review 21](./review-21-codex.md), verbatim.

---

Please do a rigorous correctness review of the latest fixes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r21, a detached checkout of commit 00f047ddc. `git diff 2a7d653b5 00f047ddc` shows everything since your review 20 (docs/research/store-concurrency/grounding/review-20-codex.md); the answers are in docs/research/store-concurrency/grounding/review-20-response.md.

What to review, against the code and the specification (docs/specs/store/memory-model.md, the build graph's docs/specs/build-primitives/build-graph/SPEC.md):

1. ST31's gate is now a type: libs/store/src/sparkles/store/gated.d (GatedDir, GatedFile, Exempt, enter/leave, moveIn). Check specifically:
   - Can any mutation of the file system reach the VFS without going through the wrapper's admission? Look at every module of libs/store/src/sparkles/store/ and at the build graph's use of the store (libs/build-graph/src/sparkles/build_graph/execute.d): raw handles the store or its helpers still hold or receive (the caller's top directory at open, the layout lock, the publication's caller directory, `moveIn`, layout retirement functions over a raw top), files opened through a gated directory, helpers generic over the handle type that a raw handle could be passed to, anything reached through `exempt()`'s raw passthrough (`RawView`).
   - Is each Exempt kind's narrowing correct and sufficient (fixed, journal, open, caller, private_, signal, mark, lease, reclaim, flush, layout), and is every use of each kind true to its row in ST31's table?
   - The admission's concurrency: the gate lock held across a durable primitive, the thread-local inside/holding flags, the refusal of store operations entered from inside a primitive, `Gate.stop` from inside a primitive, `removeTree` one entry at a time. Can a durable change still land after a stop has returned? Can the lock deadlock or be held across a flush?
   - Do store.ST31.noRawHandle and store.ST31.noOperationInsideAPrimitive establish the property, or would a broken implementation pass them?
2. For each of your review-20 findings (the three blockers, the other 18, the new filesystem-admission findings and your notes on the tests): is it closed, partly closed, or not closed, and why? The response defers some test notes to milestone 10; judge whether that is acceptable.
3. The new code this round beyond ST31: removal's precedence table, the eviction's chosen-object identity (StoreEntry.pinned), the repair pin with the change time, the refusal set (RefusalSet behind one atomic pointer), readBlob's whole-record comparison, verification's link check, the ext4 mount type, the would-block lock probe, the read-only opener's directory list and lastOpenRefusal, the declared-key check and the whole-run record format 4, explain's unsettled check, the grammar strictness, and ST26's queued uses.
4. The new and changed tests: would each pass on broken code, and what do they miss?

Out of scope: BGS6's canonical output digest, BGA7's diagnostics and BGA9/BGA13's code (milestone 10), and the block-cloning work on another branch, except where implemented code here contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 00f047ddc), and a fix. Say what you checked and found correct, and what you could not verify.
