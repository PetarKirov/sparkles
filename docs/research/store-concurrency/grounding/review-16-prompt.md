# Review 16 prompt (codex)

The prompt given to `codex exec` for [review 16](./review-16-codex.md), verbatim.

---

Please do a rigorous correctness review of a build-cache design specification and of a written proof of its correctness, as revised after two reviews of commit e7c438e18 (docs/research/store-concurrency/grounding/review-15-codex.md and review-15-claude.md). This is ordinary software verification of our own open-source build tool. Look for logic errors, gaps, contradictions and overstated claims, including any the revision introduced. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/repos/mine/sparkles-store-safety, branch feat/store-memory-model, commit 62cd35a12. Read committed files with `git show 62cd35a12:<path>`; `git diff e7c438e18 62cd35a12` shows everything since those reviews. A further independent review of 7ba9ca837 (review-16-claude.md) was answered too, in the same range. The range also holds 62cd35a12, which adds an out-of-memory rule to BGA9 and D65 (build-graph SPEC.md and decisions.md); review it too. The branch was rebased onto main; review-15 files name the pre-rebase commit 3cbf33e02, which is e7c438e18 here, and review-16-claude.md names 9b9150c91, which is 7ba9ca837.

What to review:

- docs/research/store-concurrency/grounding/review-15-response.md: for each review-15 finding (both reviews), is it closed, partly closed, or not closed, and why? Likewise for review-16-claude.md, answered in commits 9a44cb915, 4e421f58c and f10399e17.
- docs/research/store-concurrency/grounding/correctness-three-views.md: the proof (invariants I1–I10, theorems T1–T8). Check each step against the specification's rules: is every premise provided by a rule or a stated assumption, is a case missing, is a property still overstated?
- docs/specs/store/memory-model.md and docs/specs/build-primitives/build-graph/SPEC.md: consistent and implementable? Changed since review 15: ST12/ST13 (unknown-form lines and the parse cache, journals without a complete header), ST21 (results/ flushed before a digest record), ST8 (the publication's own description), ST18 (hand-off counting), ST33 (creation by path), ST31 (every opener flushes the layout), ST14 (drains), BGS6 (the outputs digest's bytes and test vector), the contract's hold wording.
- docs/specs/base/vfs/backends.md VFM8 and libs/base/src/sparkles/base/vfs/mem.d: crash-image replay's single dependency rule (a kept change keeps what it depends on; a kept move, or a change kept for another, keeps a reachable destination), choices made once, arena exhaustion reported, contents growing by doubling, a symlink's target in its creation's change.

For each finding give: severity (blocker, major, minor), a concrete sequence of steps that shows it, the rule or line it concerns, and a suggested fix. Say what you checked and found correct, and what you could not verify. If you find no blocker or major problem, say so plainly.
