# Review 17 prompt (codex)

The prompt given to `codex exec` for [review 17](./review-17-codex.md), verbatim.

---

Please do a rigorous correctness review of a build-cache design specification, of a written proof of its correctness, and of the first part of its implementation. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, contradictions, overstated claims, and code that does not do what the specification says, including anything the latest revision introduced. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/repos/mine/sparkles-store-safety, branch feat/store-memory-model, commit 3084d4e0b. Read committed files with `git show 3084d4e0b:<path>`. `git diff 62cd35a12 3084d4e0b` shows everything since your review 16 (docs/research/store-concurrency/grounding/review-16-codex.md).

A fresh Claude reviewer reviewed 2652eb1e5 in the meantime (docs/research/store-concurrency/grounding/review-17-claude.md); its findings are answered in review-17-response.md and the commits it names, all in this range. Judge those answers too.

What to review:

1. docs/research/store-concurrency/grounding/review-16-response.md: for each finding of review-16-codex.md and review-16-claude.md, is it closed, partly closed, or not closed, and why?
2. The specification docs/specs/store/memory-model.md (ST1-ST36, section 5, A1-A7) and the proof docs/research/store-concurrency/grounding/correctness-three-views.md, especially the changed ST18 (the caller's word carries the hand-off count), ST11 batches, ST33 (checked handle), A2 (byte-or-zero), ST25, section 5's replacement branch, T2/T4/T6, DB4.
3. The build-graph spec docs/specs/build-primitives/build-graph/SPEC.md: invariant 5, BGA9 (the failure allowlist and the oom_kill observation), BGA13, and decisions.md D65/D66.
4. The implementation so far, in libs/store/src/sparkles/store/: owners.d (ST2-ST6, ST34), layout.d (ST28), fork_guard.d (ST36), journal.d (ST12-ST13), holds.d (ST11, ST12, ST14, ST33), and store.d's use of them (open/close, liveness, journals, lease files, marks per collection ST17, ST4, withdrawal on a miss, the acquisition gate ST14, ST18's word and hand-off count, ST20's flush before deleting from trash/, ST29's layout collection). Does each do what its rule says? Look for races between threads of one owner and between owners, for orders of steps that break a rule, and for tests that would pass on broken code. Also milestones 4 and 5 as far as done: ST16 lookup outcomes (find with LookupOutcome), the digest record double collect (record()), ST7 generation ids and ST35 end digests on result records (format 5) and on every other record file, ST23-ST25 condemnation in place, the process refusal set, collectCondemned, a replacement moving a condemned generation, the build graph publishing as a replacement after its lookup found corruption, and eviction's ST19 inspection under its mark. Also ST21's retirements, prune token, certification and skip order, and the digest-record flushes. Rules not yet implemented (ST26, ST27, ST30-ST32) are out of scope except where implemented code contradicts them.
5. libs/base/src/sparkles/base/vfs/mem.d's crash-image replay (VFM8 in docs/specs/base/vfs/backends.md), with the two fixes for your findings 2 and 3, and libs/base/src/sparkles/base/vfs/handles.d's new File.lock/unlock/abandon and Dir.sync.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 3084d4e0b), and a fix. Say what you checked and found correct, and what you could not verify.
