# Review 27 prompt

The prompt given to `codex exec` and to `agy -p` for review 27 ([codex](./review-27-codex.md), [agy](./review-27-agy.md)), verbatim.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r27, a detached checkout of e1416c1e1, the tip of a block-cloning branch stacked on this branch's ab72c8f03. The previous review is in two reports, docs/research/store-concurrency/grounding/review-26-codex.md and review-26-agy.md (of 5179278fe, before a restack); the answers are in review-26-response.md beside them, which names each commit of this branch by hash and each block-cloning commit by subject. `git log --oneline 9e086fff7..ab72c8f03` lists this branch's answers; `git log --oneline ab72c8f03..e1416c1e1` the block-cloning branch, whose last five commits answer review 26 too (one a fixup).

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md, docs/specs/event-horizon/SPEC.md §13.8):

1. For each finding of review 26, in either report: closed, partly closed, or not closed, and why. Judge the dispositions marked specified, in part and open, and each row that says no test can reach it: is that true, and is the code right without one?
2. BGA7, now implemented (commits 814a2568b and 80f97cefa): a result's diagnostics file beside record and out/, the record's diagnostics line, the digest record's diagnostics-copy line, publication's keepDiagnostics and sealDiagnostics, lookups, borrows, verification, eviction's copy, the run's diagnostics directory, the process driver's spill, the digest-only re-execution, replay of a cached failure, and output.log as an ordinary output. Check it against BGA7, BGS5, BGS6, ST16, ST19 and ST35, and for crash and concurrency windows the store's other files already guard.
3. The other new code: breakFast's ordering and keyedWhileRecording; awaitSettled; digestOf's loop and forgetReads' order; finish's and closeStores' teardown, closeLeftover and finishAll; Store.open's rollback and protocol-directory checks; Owner.close's guard; Store.remove's onlyKey and the otherFormat outcome; forgetKeyReport; keyServes after a digest-record attempt; entries(out complete) and size/list; the block-cloning branch's seal (openDir walks, recordedDiffer's component walk, the stopped owner's comparison).
4. The interleaving harness (coordination_harness.d) and the new and changed tests: would each fail on the bug it names, and what do they miss?
5. New hazards the fixes introduced.

Out of scope: BGA9/BGA13's code and BGS6's canonical output digest and directory entries (milestone 10), except where implemented code contradicts them; and the base.sync mutex, which is reviewed apart.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at e1416c1e1), and a fix. Say what you checked and found correct, and what you could not verify.
