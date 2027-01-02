# Review 2 prompt

Sent to codex (resumed session), which stopped at its usage limit before reporting, and then, with "you are an independent reviewer" added, to a fresh Claude reviewer (`review-2-claude.md`).

Please do a rigorous correctness review of version 2 of the store's memory model, the successor to the draft you reviewed before. Be skeptical and concrete; look for correctness bugs, gaps, contradictions and overstated claims. Do not use web search; the repository and the local clones under /home/zlx/code/repos are enough. Do not edit any file.

Repository: /home/zlx/code/repos/mine/sparkles-store-safety, branch feat/store-memory-model, commit 8199695b8. Read committed files with `git show 8199695b8:<path>`.

What to review:

- docs/specs/store/memory-model.md (version 2: rules ST1-ST32, the handshake proof in section 5 with assumptions A1-A5, the verification table in section 6, decisions D1-D6).
- docs/research/store-concurrency/grounding/review-1-response.md: how each of your 19 earlier findings was answered (fixed / rejected / deferred). Check that each "fixed" really closes the failing scenario you described, and that each rejection or deferral is justified.
- docs/research/store-concurrency/grounding/review-1-verification.md: the verification of your findings against the code.
- docs/specs/build-primitives/build-graph/SPEC.md section 6 (BGS1-BGS13), which now defers the protocol to the store specification: check the two documents agree and that nothing normative is lost or duplicated in contradiction.

Version 2 describes a target design; the code (libs/store/src/sparkles/store/store.d, libs/build-graph/src/sparkles/build_graph/execute.d, libs/base/src/sparkles/base/vfs/) still implements the old protocol. Use the code to judge feasibility and to find consumers or paths the specification forgets, not to report that the code does not yet implement version 2.

Check in particular:

1. The handshake proof: every interleaving of hold (announce, check, use), collection (mark, scan, move, unmark), publication, condemnation, release and journal rotation, owner registration and death, garbage collection of dead owners, and two collectors. Does each case of the proof follow from A1-A5? Are A1-A5 true on Linux local file systems (ext4, btrfs, xfs, tmpfs, overlayfs) and macOS APFS?
2. Liveness by flock (ST2-ST6): registration order, the .new- file, probing with a shared non-blocking lock, close order, descriptor inheritance across fork/exec, two stores in one process, PID namespaces and containers sharing a bind mount, and whether "death is permanent" really holds.
3. Condemnation in place (ST23-ST25): stale condemnations, inode reuse, a condemned key blocking publication, interaction with replacement, verification and the whole-run record (BGS12).
4. Borrowed reads (ST15) and lookup outcomes (ST16): can a borrow still combine two generations or report corruption for a moved generation?
5. Recency from timed use lines (ST26-ST27) and folding; layout lock (ST28) with read-only openers and older layouts; durability (ST31) and its cost; file-system checks (ST32).
6. Whether every rule is falsifiable by the test the verification table names, and whether any needed test is missing.

Output: a numbered list of findings, most severe first. For each: severity (blocker / major / minor), the rule or claim it concerns, a concrete failing scenario (a step-by-step interleaving or input), evidence (file:line at commit 8199695b8, or the property of the operating system relied on), and a proposed fix. Then a short list of claims you checked and found correct, and say plainly what you could not verify.
