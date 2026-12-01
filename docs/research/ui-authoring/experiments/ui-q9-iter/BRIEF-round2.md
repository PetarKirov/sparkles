# UI-Q9 prototype, round 2, part B: full CSS Grid and subgrid compliance

Round 2 has one goal: this prototype's CSS Grid Level 2 and subgrid layout
becomes **fully compliant**, checked against Firefox, Chromium and WebKit.

The owner's rule comes first. Only once the layout is fully compliant and
every performance gap is closed (round 3) may later rounds consider tactically
reducing Grid or subgrid functionality. Round 4 does that, and only where the
reduction buys significant simplification or speed.

So this round does not cut features and does not optimise. Keep round 1's
costs from getting worse without a reason, and note any cost you add.

Part A, run by another agent in parallel, builds the three-browser oracle: the
voted goldens and the corpora. You, part B, make the engine pass it.

## Read first

- `BRIEF-round1.md` and `NOTES.md`. Read all of it, especially the "Round 1"
  section's gap table, the open gaps and the 23 Taffy failure clusters.
- `docs/research/ui-layout/css-grid-oracle.md`. §5.4 gives the vote policy and
  §5.5 the integer mapping; compare edges, never widths.
- `../ui-q9-reviews/*/REVIEW.md`: the findings round 1 left open.
- `../proto-viewer/README.md`. The viewer hosts the frozen `ui-q9-grid`, and
  goal 5 retargets it.
- CSS Grid Level 2 (https://www.w3.org/TR/css-grid-2/) and the parts of CSS
  Box Sizing, Alignment and Writing Modes it depends on. The spec is the
  authority whenever the browsers disagree.

## Goals, in order

1. **Close every open gap in round 1's table:**
   - margins, including `auto` margins, and min-/max-width/height in the
     core's `Lay` (125 Taffy fixtures skip on these);
   - the §12.1 re-run, and orthogonal flows and aspect ratios where it needs
     them;
   - named lines, `span name`, and `grid-template-areas` implicit names;
   - first and last baselines across several rows, with Taffy's
     `baseline_multiline` cases;
   - subgrid line names, and a container-relative subgrid inset during the
     host's column sizing;
   - self-alignment `safe`/`unsafe`, and multi-track `grid-auto-*`;
   - absolutely positioned grid items, using the grid area as the containing
     block;
   - `aspect-ratio`;
   - percentage padding and gaps;
   - `overflow: scroll` gutters;
   - vertical writing modes, and `direction` inherited through the
     environment.

   Then fix the 23 Taffy failures by root cause.

2. **Read the voted goldens** as soon as part A commits them:
   - run `git merge proto/ui-q9-r2-oracle` from time to time;
   - the goldens appear under `fixtures/oracle/`, with a `SCHEMA.md`;
   - until they land, keep using round 1's Firefox goldens.

   The gate:
   - every `agreed` and `majority` fixture passes;
   - every `disputed` fixture with an override passes the override;
   - every `disputed` fixture without one is listed;
   - nothing is skipped.

   Each remaining skip needs a reason that is not "unsupported", or the gate
   is not met. Replace round 1's skip floor with a pass floor that only rises.

3. **Keep every round-1 invariant green:**
   - cache on equals cache off;
   - measure equals arrange;
   - edges abut;
   - track sums plus gaps equal the content box;
   - frame-owned params;
   - `fragment` keeps the a11y order;
   - all 120 existing tests pass on LDC and DMD;
   - new features get invariant and fuzz coverage too.
4. **Fix the viewer's layout bugs:** the dashboard overflows at 360 px, and the
   subgrid form's values overflow their fieldsets. Each fix comes with a test.
5. **Point the proto-viewer at `ui-q9-iter`:**
   - an adapter beside `adapters/q9grid`, with sync generating the hooked
     copy from this tree;
   - regenerate its screenshots and goldens;
   - keep `q9-grid` working as the frozen baseline.

Do not build round 4's alternatives (bounded layout-time materialisation, a
narrow per-axis subgrid record, Grid in core). If compliance work shows what
one of them would cost or save, write that down in the notes.

## Coordination with part A

- Part A works in `~/code/repos/mine/sparkles-ui-q9-r2-oracle` on branch
  `proto/ui-q9-r2-oracle`. It owns `fixtures/oracle/`, the oracle harness and
  the browser `nix/` changes.
- Do not edit those files. If you need something from the schema, write it
  under "Requests to part A" in `NOTES.md`; it will be relayed.
- You own `src/`, `NOTES.md`, the other fixture files, and `../proto-viewer/`.
- To check a case against a browser yourself, use `fixtures/record.py`, or
  part A's harness once it exists, in `nix develop .#ui-research` on
  pc2-local.

## Mechanics

- **Worktree:** `~/code/repos/mine/sparkles-ui-q9-r2-engine`, on branch
  `proto/ui-q9-r2-engine`, based on `docs/spec-ui-authoring` (PR `#775`).
- **Running:** `./run.sh '<cmd>'` from this directory enters the repo's dev
  shell. Tests:
  `./run.sh 'dub test --compiler=ldc2 --skip-registry=all'`, and the same with
  `dmd`.
- **Commits:**
  - commit at each milestone (each closed gap, or a group of them);
  - conventional commits with the body wrapped at 80 columns;
  - end each message with
    `Claude-Session: https://claude.ai/code/session_014Bn9vDgM3dGaPfLH4eUQj8`,
    and no Co-Authored-By;
  - the hooks must pass; never `--no-verify` or SKIP past a real failure;
  - stage new files before any flake build;
  - do not push, and do not touch other branches.
- **Host:** this machine is low on memory, and part A shares it.
  - Run every local dub or nix build under
    `flock /tmp/claude-1000/ui-q9-r2-build.lock <cmd>`, one at a time.
  - For long runs, use pc2-local: 32 cores and 60 GiB; `ssh pc2-local` with a
    fish login shell, so wrap commands in `bash -lc "…"`; push the branch to
    `ssh://pc2-local/home/petar/code/repos/mine/sparkles`, then run
    `git worktree add` there.
- **Dev shell:** never start `nix develop` with a cwd under
  `/home/zlx/code/tmp`.
- **Code:** keep `@safe pure nothrow @nogc` on hot paths, as the existing code
  does. Commit no build outputs. Goldens are JSONL.

## Output

- **`NOTES.md`:** add a "Round 2" section with:
  - the pass/fail/skip counts per corpus, before and after;
  - each gap closed, with the fixtures it fixed;
  - every disputed or overridden case, with the spec reasoning;
  - every cost change you saw;
  - open questions for round 3, the performance round.
- **Reply:** a summary of at most 70 lines covering:
  - the counts on both compilers;
  - the corpus gate status;
  - the gaps that are closed and any that are still open;
  - the viewer's state;
  - the commits.
