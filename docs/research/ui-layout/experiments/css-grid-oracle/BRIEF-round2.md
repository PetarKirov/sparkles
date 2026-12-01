# UI-Q9 round 2, part A: a three-browser CSS Grid oracle

Round 2 of the UI-Q9 prototype has one goal: the prototype's CSS Grid Level 2
and subgrid layout becomes **fully compliant**, checked against Firefox,
Chromium and WebKit. Performance and design simplifications wait for rounds 3
and 4. Part B, run by another agent in parallel, makes the engine compliant.
You, part A, build the oracle that decides what "compliant" means.

## Read first

- `docs/research/ui-layout/css-grid-oracle.md`, the study. Its §5 is the
  pipeline to build, and §6 is its work estimate.
- This directory's `README.md` and the throwaway Python prototype. It is kept
  as evidence, and per AGENTS.md "Scripts are D" it is to be rewritten in D,
  not extended.
- `results/{chromium,firefox,webkit}.json.zst`, the three engines' layouts of
  Taffy's 592 grid fixtures. They are already enough to vote on.
- `docs/research/ui-authoring/experiments/ui-q9-iter/fixtures/`: the round-1
  Firefox goldens (`taffy-grid/`, `review-expected.jsonl`,
  `spec-overrides.jsonl`) and `record.py`. Part B's engine reads these today.
- `docs/research/ui-authoring/experiments/ui-q9-iter/NOTES.md`, its "Round 1"
  section, to see which features part B still lacks.

## Goals, in order

1. **Schema and voted Taffy goldens first, committed early,** because part B
   is waiting on them.
   - Define the fixture and golden schema (§5.1, §5.4): language-neutral JSONL,
     sharded, holding each engine's versions and the vote record.
   - Vote the three existing results:
     - unanimous → `agreed`;
     - 2 of 3 → `majority`, naming the dissenter;
     - neither → `disputed`, with no golden unless a spec-reviewed override
       exists.
   - Write the goldens to
     `docs/research/ui-authoring/experiments/ui-q9-iter/fixtures/oracle/`.
     Write a short `SCHEMA.md` beside them that part B can code against.
   - Keep the edge-rounding rule of §5.5: compare edges, never widths.
2. **A D harness** in `tool/` in this directory, a dub package with relative
   `path=` dependencies and the managed build types:
   - a fixture → HTML renderer;
   - a localhost batch server (`sparkles:http`, or the simplest thing that
     works);
   - launchers for the three Nix-pinned engines, from the opt-in `ui-research`
     shell (extend it if something is missing; never the default shell or
     `ciPackages`);
   - the calibration probe, run first;
   - per-fixture iframes with K in flight;
   - version stamping;
   - a drift report on regeneration.

   Reproduce the existing Taffy results with it. Agreement with the Python
   run is the acceptance test.

3. **Widen the corpus beyond Taffy:**
   - the WPT `css/css-grid` static `checkLayout` tests (§5.2.2);
   - the WPT and Ladybird subgrid tests as a subgrid seed set (§5.2.3).

   Include what part B must now support:
   - margins and min/max sizes;
   - named lines and `span name`;
   - first and last baselines across several rows;
   - absolutely positioned grid items;
   - `aspect-ratio`;
   - percentage padding and gaps;
   - `overflow: scroll` gutters;
   - vertical writing modes and `direction`;
   - subgrid line names and its insets during the host's sizing.

   Every fixture you exclude needs a reason; "hard to translate" is not a
   reason to drop a feature from scope.

4. **The fuzzing loop (§5.7):**
   - a seeded D generator over the schema, weighted towards the hard parts the
     study lists;
   - Taffy in process as the fast second opinion, if building it is cheap.
     Otherwise use browsers only, on a sample;
   - a shrinker that re-votes at each step;
   - a mode that writes shrunk cases into the corpus.

   It runs on demand or as an `@slow` job, never inside `ci test`.

For each `disputed` fixture, read the spec section and propose an override
with its reasoning in `spec-overrides.jsonl`. Mark each proposal as needing
the owner's review; do not decide it alone.

## Coordination with part B

- Part B works in `~/code/repos/mine/sparkles-ui-q9-r2-engine` on branch
  `proto/ui-q9-r2-engine`. It owns `ui-q9-iter/src/`, `NOTES.md` and the
  viewer, and merges your branch to pick up goldens. Do not edit those files.
  You own this directory, `ui-q9-iter/fixtures/oracle/`, and the `nix/`
  changes for the browsers.
- When the schema has to change after part B has started, make it additive,
  or record the change in `SCHEMA.md` with a version field.

## Mechanics

- **Worktree:** `~/code/repos/mine/sparkles-ui-q9-r2-oracle`, branch
  `proto/ui-q9-r2-oracle`, based on `docs/spec-ui-authoring` (PR `#775`).
- **Commits:**
  - commit at each milestone; goal 1 should be the first;
  - conventional commits, with the body wrapped at 80 columns;
  - end every message with
    `Claude-Session: https://claude.ai/code/session_014Bn9vDgM3dGaPfLH4eUQj8`,
    and add no Co-Authored-By;
  - the hooks must pass. Never use `--no-verify` or SKIP to get past a real
    failure;
  - stage new files before any flake build;
  - do not push, and do not touch other branches.
- **Host:** this machine is low on memory.
  - Run every browser batch, and anything heavier than a single small dub
    build, on pc2-local:
    - 32 cores and 60 GiB;
    - `ssh pc2-local`, with a fish login shell, so wrap commands in
      `bash -lc "…"`;
    - get the branch there with
      `git push ssh://pc2-local/home/petar/code/repos/mine/sparkles proto/ui-q9-r2-oracle:refs/heads/proto/ui-q9-r2-oracle`
      and a `git worktree add` there;
    - long jobs run as a tab in its zellij session `sparkles`:
      `zellij -s sparkles action new-tab --name <n> --cwd <dir> -- <cmd>`.
  - Any local dub or nix build runs under
    `flock /tmp/claude-1000/ui-q9-r2-build.lock <cmd>`, because part B shares
    this host.
- **Dev shell:**
  - never start `nix develop` with a cwd under `/home/zlx/code/tmp`;
  - the repo's shell is entered from the worktree root;
  - the browsers are in `nix develop .#ui-research`.
- **Fixtures:** all the work lives git-tracked in the repo, and is
  reproducible from its dev shells. Commit no build outputs. Compress large
  goldens (zstd) or shard them, as round 1 did. Prettier and
  pretty-format-json disagree on `.json`, so goldens are JSONL.

## Output

- Keep this directory's `README.md` current: how to regenerate, the vote
  counts per corpus, the excluded fixtures and why, and the timings.
- Reply with a summary of at most 60 lines:
  - each corpus's size and its agreed, majority and disputed counts;
  - the engine versions;
  - the schema's path;
  - the proposed overrides;
  - the harness timings;
  - the commits you made.
