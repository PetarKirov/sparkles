# UI-Q9 prototype — iteration round 1: correctness, then sound measurement

You own `experiments/ui-q9-iter/` (this directory), a fresh copy of `ui-q9-grid/` (which
already contains everything from `ui-q9-geometry/` plus the Q2 work). Iterate it
toward the best design; nothing is approved yet. Do not modify `ui-q9-grid/`,
`ui-q9-geometry/`, the review copies, or any git repo; do not commit or push.

## Read first

- This directory's `NOTES.md` (Q2 claims), `NOTES-q9.md` (Q1/option A claims),
  `NOTES-primitives.md`, and `../ui-q9-reviews/brief.md` (the
  context and decisions so far).
- Both reviews, in full:
  `../ui-q9-reviews/codex/REVIEW.md` (32 findings; tests in
  `../ui-q9-reviews/codex/ui-q9-grid/src/review_grid_oracles.d`,
  `../ui-q9-reviews/codex/ui-q9-geometry/src/review_geometry_oracles.d`; Firefox CSS
  oracles in `../ui-q9-reviews/codex/probes/`) and
  `../ui-q9-reviews/agy/REVIEW.md` (tests in
  `../ui-q9-reviews/agy/ui-q9-grid/src/adversarial_probes.d`; NOTE: agy's probes assert
  the _buggy_ behaviour — invert each into an assertion of the correct result).

## Round 1 goals, in order

1. **Regression suite first.** Port every reviewer test into this tree as a
   failing oracle of the correct behaviour (`src/review_*.d`). For CSS cases use
   codex's Firefox-recorded results (`probes/firefox.json`) as the oracle; where
   Firefox and the spec disagree (subgrid empty-edge padding), say which you
   follow and why. Record the failing count before any fix.
2. **Fix every confirmed bug** (both reviews), root cause not symptom. In
   particular:
   - soundness: layout/painter params must not carry indirections into the
     arena (`ui.layout`/`ui.painter`/`keep`, `uicore.d:506,1951`). Decide the
     rule (e.g. `!hasIndirections!L`, or slices copied into the frame arena by
     a declared field list) and enforce it at compile time; note the AUT/UI-Q8
     wording it implies.
   - the intrinsic cache: results must be identical with the cache on/off
     (make that a test over every page and fuzzed trees); key entries by the
     full effective constraint (width, definiteness, container basis/width,
     publication version) instead of 2 fixed slots; invalidate on host
     publish; restore container context on a hit. State the complexity bound
     you can actually prove and test it on the reviewers' shapes (3-width
     chains, nested containers, nested subgrids, flat data grid).
   - measure/arrange agreement (text `grow`/`percent` wrapping, column
     `percent`, stack wrap, grid `percent`), and a test that every node's
     `heightFor(arranged width)` equals its arranged height.
   - grid: track sizing (§11, spanning/flex, automatic minimums, fit-content,
     auto-fit with zero minima, large flex factors), placement (§8.5 order,
     negative lines, occupancy memory bounded by actual extent, not sum of
     coordinates; hard caps from AUT25), subgrid (1×1 overflow, standalone
     axis, collapse, basis), rounding (total == container always; cumulative
     edges), baselines.
   - memo/mapMsg must not perturb layout (no wrapper nodes, or transparent
     ones), memo keys must cover store/surface/theme or be documented as unsafe.
   - Q9: hidden/clipped/disabled nodes can't receive focus or dispatch;
     animation hit-testing matches what is painted (decide the rule, cite the
     animation research); overlays with clipped anchors; empty lists with stale
     selection; anchor corrections on width change; deleted anchors re-commit;
     integer overflow (thumb maths, `ubyte` lengths, `step` range); ghosts
     paint below modal overlays and don't leak.
   - accessibility order: add a `fragment` (or equivalent) so subgrid forms and
     sticky columns keep label→value Tab/semantics order; test it.
3. **Sound measurement.** Rebuild the benchmarks:
   - ablation of the Q2-on-Q9 overhead with same-build switches (record size,
     counters/instrumentation, per-element cache, size-group mechanism,
     intrinsic dispatch), so each cost is attributed;
   - an interaction-trace benchmark replayed identically on every variant:
     resize sweep, hover/tooltip, open/close overflow menu, scroll jump, list
     insert/delete above the viewport, animation start/retarget/exit; report
     work-to-first-correct-frame, per-frame cost, p99, peak memory, and a
     presentation checksum (draw list + hit targets + focus order) compared
     across variants;
   - fix the layout-only bench (reset between iterations), black-box the
     length microbench result, and redo the shaping-cache hit rate with a
     realistic text corpus and a correct width trajectory;
   - re-run Q9 A vs B on the trace (B gets the reviewers' fairer variant:
     stable gutter / logical anchor) so the earlier A-vs-B conclusion is
     re-tested, not assumed.
4. **Re-evaluate the protocol** after the fixes: which of the 3+5 additions are
   still needed, which bugs came from the general participation mechanism, and
   what a narrow per-axis subgrid interface would remove. Do NOT yet build the
   design alternatives (bounded layout-time materialisation, narrow subgrid,
   Grid in core) — round 2 does that; but write down what each would need.

## Mechanics

- `./run.sh '<cmd>'` from this directory enters the pinned dev shell. Tests on
  LDC and DMD:
  `./run.sh 'dub test --compiler=ldc2 --skip-registry=all'`, same with `dmd`.
  Bench: `./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i <filter> --bench --perf --group-by=case'`.
- `run.sh` enters the repository's own dev shell from the worktree root.
- This machine is low on memory: one build at a time. For long benchmark runs
  you may use pc2-local (ssh pc2-local; fish login shell, wrap commands in
  `bash -lc`); copy the directory there with rsync under `~/ui-q9-iter/` and
  adjust run.sh paths. Optional.
- Keep `@safe pure nothrow @nogc` hot paths as the existing code does.

## Output

Update `NOTES.md` (keep a "Round 1" section with: regression counts before/after,
each fix with the finding it closes, findings you reject with reasons, the new
cost tables with methodology, the revised protocol list, and open questions for
round 2). Reply with a ≤ 70-line summary: pass/fail counts on both compilers,
which findings are closed/rejected, the headline numbers, and what changed in
the protocol.
