# Review 28 prompt

The prompt given to `codex exec` and to `agy -p` for review 28 ([codex](./review-28-codex.md), [agy](./review-28-agy.md)), verbatim. Codex's first run was stopped by its service, which flagged the session as a possible security risk; the same prompt run again completed.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r28, a detached checkout of 19c8c83a2, the tip of a block-cloning branch stacked on this branch's 7ae1dce49. The previous review is in two reports, docs/research/store-concurrency/grounding/review-27-codex.md and review-27-agy.md (of e1416c1e1, before a restack); the answers are in review-27-response.md beside them, which names each commit of this branch by hash and each block-cloning commit by subject. `git log --oneline a79d06486..7ae1dce49` lists this branch's answers; `git log --oneline 7ae1dce49..19c8c83a2` the block-cloning branch, whose last commit answers review 27 too.

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md, docs/specs/event-horizon/SPEC.md §13.8, docs/specs/build-primitives/task-dag/SPEC.md where the output spool and process driver are concerned):

1. For each finding of review 27, in either report: closed, partly closed, or not closed, and why. Judge the dispositions marked specified, in part and open, and each row that says no test can reach it: is that true, and is the code right without one?
2. The BGA7 follow-up (222da4eb9, bcf798b8b, 98a801801): the output spool's loss tracking and its spill read-back, the stored diagnostics' encoding, the one replay path, the run's copy, ProcessDriver.runApart for the digest-only remake and the redaction flag through expansion, readDiagnostics and verification's unverified list, the results-bound charge, the record grammar, and the BGS3 status-adoption rule. Check them for crash, concurrency and partial-failure windows.
3. The other new code: the output listing's links and keyedDigest; the unkeyed link (librarySearch's completeness); finish's and closeLeftover's executor handling and closeRefused; remove-key's routing to forget-key; Owner.close's release; entries()'s handling of an unread record; the seal's regular-only and no-follow opens.
4. The tests, new and changed: would each fail on the bug it names, and what do they miss?
5. New hazards the fixes introduced.

Out of scope: BGA9/BGA13's code and BGS6's canonical output digest and directory entries (milestone 10), except where implemented code contradicts them; and the base.sync mutex, which is reviewed apart.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 19c8c83a2), and a fix. Say what you checked and found correct, and what you could not verify.
