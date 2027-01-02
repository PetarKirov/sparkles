# Review 18 prompt (codex)

The prompt given to `codex exec` for [review 18](./review-18-codex.md), verbatim.

---

Please do a rigorous correctness review of a build-cache design specification, of a written proof of its correctness, and of its implementation. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, contradictions, overstated claims, and code that does not do what the specification says, including anything the latest revisions introduced. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/repos/mine/sparkles-store-safety, branch feat/store-memory-model, commit e57811e47. Read committed files with `git show e57811e47:<path>`. `git diff 3084d4e0b e57811e47` shows everything since your review 17 (docs/research/store-concurrency/grounding/review-17-codex.md).

What to review:

1. docs/research/store-concurrency/grounding/review-17-response.md, its "Codex" section: for each of your 24 findings, is it closed, partly closed, or not closed, and why? Check these fixes explicitly against the code, not only the response:
   - the one typed ST19 inspection (`inspect` in libs/store/src/sparkles/store/store.d) and every collector's use of it: eviction, collectCondemned, replacement (trashExistingForReplace), removal;
   - the build graph's per-lookup (key, outcome, generation) candidates and the repair that targets only the key and generation found corrupt (libs/build-graph/src/sparkles/build_graph/execute.d: lookup, repairOf, recordedResult, publishRun; the store's `publish(..., repairs)`);
   - prune's proof of absence (pruneManifests, presence) and the staged record writes (stagedWrite);
   - the rest: close inside an operation, putBlob's word, holdAll's condemnation check, hand-off counting, verify inside the gate, per-thread results, refusals across fork, readBlob, ST16 precedence, publication exits, condemnation cleanup and eviction-due, the records bound under the mark, removal of record-only keys, retirements spanning the operation, the record grammar.
2. Layout-7 milestone 7, publication and crashes: ST7, ST8 (libs/store/src/sparkles/store/seal.d: sealing a staged generation, one description for hash and flush, read-only modes, link counts; unsealing before deletion), ST9, ST10 (eviction-due before and after each rename, a dead claim renamed back), ST31 (the flush order, every opener's flush of the fixed directories, the fail-stop after a failed directory flush: durableStopped and every durable change gated on it), ST35's staged record files, ST30. The file-system additions in libs/base/src/sparkles/base/vfs (Stat.links, File/Dir.setPermissions) and libs/event-horizon-sys/src/sparkles/event_horizon/sys/vfs.d (link counts from fstatat and statx, F_FULLFSYNC on macOS).
3. Layout-7 milestone 8, recency: ST26 (use lines, `noteUse`/`noteUses`, Holds.useAll's hourly throttle on the monotonic clock, recency from U lines only and publication when none) and ST27; the build graph's collection of uses (adopted hits, actions a whole-run record serves when reached) written at the run's end.
4. The tests that claim to cover these: the @slow crash-image test store.ST31.crashImagesKeepGenerationsWhole and the process-death test store.ST30.processDeathAtEveryCall, store.ST8._, store.ST10._, store.ST26.*. Would they pass on broken code? What schedules or images do they miss?
5. The specification (docs/specs/store/memory-model.md) and proof (docs/research/store-concurrency/grounding/correctness-three-views.md) where these milestones or the review-17 answers changed them, and the build-graph spec's invariant 5, BGA9 and BGA13 (BGA9's condition 2 and BGA13 are still unimplemented, milestone 10; D66 is undecided).

Out of scope: ST32 (milestone 9) and BGS6's canonical output digest, BGA7's diagnostics and BGA9/BGA13's code (milestone 10), except where implemented code contradicts them.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at e57811e47), and a fix. Say what you checked and found correct, and what you could not verify.
