Please do a rigorous correctness review of the store memory model as revised after your review 3. Be skeptical and concrete; look for correctness bugs, gaps, contradictions and overstated claims, including any the revision introduced. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/repos/mine/sparkles-store-safety, branch feat/store-memory-model, commit 36f614e98. Read committed files with `git show 36f614e98:<path>`.

What to review:

- docs/specs/store/memory-model.md: rules ST1–ST36, the handshake proof (§5) and assumptions A1–A6, the verification plan (§6), decisions D1–D8.
- docs/research/store-concurrency/grounding/review-3-response.md: for each of your review-3 findings, does the revision actually close it? Say which are closed, partly closed, or not closed, and why.
- docs/specs/build-primitives/build-graph/SPEC.md §6 (BGS1–BGS13): does it agree with the store specification?
- New mechanisms deserve particular scrutiny: acquisitions and their exclusion from release and own-hold removal (ST11, ST14, ST18); withdrawal lines `D <key>` counted against `H <key>` (ST11, ST12, D7); per-collection marks (ST17); the borrow's step order (ST15); inspection under the mark (ST19, ST21); the outcome order (ST16); `end <digest>` records and the flush rules (ST31, ST35, ST20); the one-tree mount check (ST32); forked children (ST36); layouts before 7 collected only on request (ST29, D8).

For each finding give: severity (blocker, major, minor), a concrete schedule or input that shows it, the rule or line it concerns, and a suggested fix. Say what you checked and found correct, and what you could not verify. If you find no blocker or major problem, say so plainly.
