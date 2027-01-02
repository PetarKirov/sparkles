# Review 29 prompt

The prompt given to `codex exec` and to `agy -p` for review 29 ([codex](./review-29-codex.md), [agy](./review-29-agy.md)), verbatim.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r29, a detached checkout of 6d9cc7ddb, the tip of a block-cloning branch stacked on this branch's 04c322ef4. The previous review is in two reports, docs/research/store-concurrency/grounding/review-28-codex.md and review-28-agy.md (of 19c8c83a2, before a restack); the answers are in review-28-response.md beside them, which names each commit of this branch by hash and each block-cloning commit by subject. `git log --oneline 56528b0ff..04c322ef4` lists this branch's answers; `git log --oneline 04c322ef4..6d9cc7ddb` the block-cloning branch, which had no finding of its own this round. Also answered before the reports were saved: `git log --oneline 7ae1dce49..56528b0ff` (9df5957a4 and 9353a2217 among them).

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md, docs/specs/event-horizon/SPEC.md §13.8, docs/specs/build-primitives/task-dag/SPEC.md where the output spool and process driver are concerned):

1. For each finding of review 28, in either report: closed, partly closed, or not closed, and why. Judge the dispositions marked specified, in part and open, and each row that says no test can reach it: is that true, and is the code right without one?
2. The diagnostics follow-up (601934c34, bca2da9db, 293e0dccb, 0ee112113, f5bd3a270, f88848b8d, 4d5d3f26c, ffacfba94, 2684c1ceb, e1cd908d1): the spill file reopened as the regular file made, the canonical transcript grammar, the in-process spill close, the forced end of file keeping its fragment, format 8 and format 7 diagnostics, the cancelled remake, the remake under its memory limit, the adopted failure as the verdict whole, and every result taken judged as a hit. Check them for crash, concurrency and partial-failure windows.
3. The other new code: a producer with links giving its consumers no digest, and the remake refusing a link (9df5957a4); dependentLibraries completeness and its three callers; publishedDiagnostics and servedDiagnostics; verify's unverified reporting; the seal's notAsStated check; publishRun's notice guard; forgetKeyReport; size; entries() on a missing record and a dangling results link.
4. The tests, new and changed: would each fail on the bug it names, and what do they miss?
5. New hazards the fixes introduced.

Out of scope: BGA9/BGA13's code and BGS6's canonical output digest and directory entries (milestone 10), except where implemented code contradicts them; and the base.sync mutex, which is reviewed apart.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 6d9cc7ddb), and a fix. Say what you checked and found correct, and what you could not verify.
