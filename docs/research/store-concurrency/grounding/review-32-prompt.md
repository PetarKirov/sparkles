# Review 32 prompt

The prompt given to `codex exec` and to `agy -p` for review 32 ([codex](./review-32-codex.md), [agy](./review-32-agy.md)), verbatim. Codex's first run was stopped by its service, which flagged the session; the same prompt, run again, completed.

---

Please do a rigorous correctness review of the latest changes to a build-cache implementation and its specification. This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, races, contradictions, overstated claims, and tests that would pass on broken code. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/tmp/store-safety-r32, a detached checkout of 45c148265, the tip of a block-cloning branch stacked on this branch's 132115bdd. The previous review is in two reports, docs/research/store-concurrency/grounding/review-31-codex.md and review-31-agy.md (of edf573674, before a restack); the answers are in review-31-response.md beside them, which names each commit of this branch by hash and each block-cloning commit by subject. `git log --oneline c8f654516..132115bdd` lists this branch's answers; `git log --oneline 132115bdd..45c148265` the block-cloning branch, whose last four commits answer codex's finding 13. The owner adopted a redesign of BGK9 (design-bgk9-astra.md beside the reports): until it lands, the parser and search model are contained so that what they cannot read or do not model leaves the link unkeyed; judge that containment, not the redesign.

What to review, against the code and the specifications (docs/specs/store/memory-model.md, docs/specs/build-primitives/build-graph/SPEC.md, docs/specs/event-horizon/SPEC.md §13.6 and §13.8, docs/specs/build-primitives/task-dag/SPEC.md where the output spool and process driver are concerned):

1. For each finding of review 31, in either report: closed, partly closed, or not closed, and why. Judge the dispositions marked specified, in part and open, and each row that says no test can reach it: is that true, and is the code right without one?
2. The new code: other entry kinds among a producer's outputs; dependentLibraries' forms (extended numbering, BSD names, compressed sections, terminators, thin archives, bitcode); results/ opened without following a link everywhere and absentDir's no-follow stat; verify's unverified reporting; publish's adoption (no required paths, the hand-off count, a throwing accepts, a failed link's reliances); the seal's fallback identity check; a cancelled making marking no producer failed; the whole-run record's format 9.
3. The diagnostics follow-up (751590304 through b63bc1ae6): the forced end of file's read numbering and eofForcedIncomplete, the spill file's identity and trusted base, the 64 MiB cap and bounded reader, the run copy's no-follow path, the remake's memory-limit verdict, a throwing handler's run copy.
4. The tests, new and changed: would each fail on the bug it names, and what do they miss?
5. New hazards the fixes introduced.

Out of scope: BGA9/BGA13's code and BGS6's canonical output digest and directory entries (milestone 10), except where implemented code contradicts them; and the base.sync mutex, which is reviewed apart.

For each finding give: severity (blocker, major, minor), the exact schedule or input that shows it, where (file and line at 45c148265), and a fix. Say what you checked and found correct, and what you could not verify.
