# UI-Q9 prototype, round 3: close every performance gap

Round 2 made this prototype's CSS Grid Level 2 and subgrid layout compliant
against Firefox, Chromium and WebKit. It also made layout slower than round 1.
Round 3 has one goal: **close every performance gap round 2 opened, without
losing any compliance.**

The owner's rule still holds. Only once the layout is compliant and every
performance gap is closed may round 4 consider tactically reducing Grid or
subgrid functionality, and only where that buys significant simplification
or speed. So this round cuts no features. A gap you cannot close is
explained instead: measured, attributed to a cause, and shown to be the price
of a feature round 4 could trade away.

## Read first

- `BRIEF-round2.md` and `NOTES.md`: the "Round 2" section, especially "Cost",
  "Open questions for round 3 (performance)", "Closing round 2" and "What
  remains".
- `docs/guidelines/benchmarking-and-profiling.md`: the measure → profile →
  fix loop.
- `docs/research/ui-layout/css-grid-oracle.md` §5.4–§5.5 and
  `fixtures/oracle/SCHEMA.md`, so no change weakens what "passes" means.
- `results/round1-bench-ldc.txt` and the `results/round2-*-bench-*` logs.

## The gaps

LDC `-b bench`, instructions per iteration, round 1 → round 2 (from NOTES,
measured before the last three round-2 passes, which added about 0.5 % in
all):

| case                                                  | round 1 → round 2 |
| ----------------------------------------------------- | ----------------- |
| Q9 pages, option A, per frame                         | +7 % … +20 %      |
| Q9 pages, option B                                    | +7 % … +17 %      |
| Q2 grid pages (dashboard, cards, subgrid rows), frame | +16 % … +20 %     |
| Q2 grid, layout only                                  | +18 % … +25 %     |
| rows/columns (no grid), layout only / frame           | +15 % / +9 %      |
| subgrid form, size group                              | +17 % … +30 %     |
| nested grids/subgrids, depth 11–23, cached            | +24 % … +30 %     |
| nested grids, depth 11–23, **no cache**               | +41 % … +217 %    |

"Closed" means the current engine is within noise of round 1 on that case,
or faster. A case may stay slower only with an explanation as above, which
the owner then accepts or rejects.

## Goals, in order

1. **Re-baseline.** Measure round 1 (the code as it was at round 1's
   recorded results) and the current tree on the same host, same build,
   same benchmark set, in one sitting, on pc2-local. Instructions are the
   measure; record times too. This replaces the table above.
2. **Profile.** `perf` is already in the dev shell (`devPackages`). Profile
   each slow case, and break Grid's cost down by phase: placement, the item
   record lookup (`itemOf`), line resolution (`Lines`), contributions, the
   §12.1 re-run, and the step-3.3 limit sums. Record where each case's
   extra instructions go before changing anything.
3. **Close the gaps, biggest first.** The suspects NOTES names:
   - `Lay` grew by the CSS fields, and `NodeRec` by 9 bytes;
   - every flow child pays a `css == none` test per helper; decide between a
     per-node "has CSS" bit in the hot record and a hot/cold `NodeRec`
     split (open question 2);
   - Grid's per-item costs above;
   - the no-cache nested blow-up: extra min-content queries from flooring a
     limited contribution by the minimum. Decide whether limited
     contributions reuse a cached minimum (open question 3);
   - anything the profile finds that NOTES does not name, such as an item
     sized twice where once would do.

   Each fix is its own commit, with its before and after numbers in the
   message.

4. **Decide integer against 1/64 px node geometry** (open question 4) with
   measurements: what fractional rects cost per frame, and which fixtures
   each choice passes.
5. **Price the line-budget protocol.** The two in-scope skips
   (`grid-align-baseline-line-clamp-001.tentative#7`, `#9`) need a line
   budget handed down with the height query, in the cache key. Prototype
   it behind a switch, measure its cost on every page, and report. Keep it
   only if the cost is within noise; otherwise leave the switch off and
   let the owner decide.
6. **Fix the viewer's three visible flaws**, each with a test:
   - `forms-px-360` breaks "Europe/London" across lines;
   - the dashboard's toolbar sits flush against its heading;
   - at 360 px the dashboard's `»` is pushed to the right edge.
7. **Correct NOTES.** On 2026-12-05 the owner approved two choices that
   NOTES recorded as theirs before they had: the tier's relative bias bound
   (decision 7), and keeping lone DejaVu and monospace text runs in scope.
   Say so, with the date, where each is recorded.

## Invariants

Every change keeps all of these green. Check them before each commit:

- every corpus at round 2's counts: taffy-grid 590/590, review 46/46,
  wpt-check-layout 3,406, wpt-subgrid 335, ladybird-subgrid 33, fuzz 3,
  engine-utopia 19; no new fail or skip, and the floors and ceilings only
  move in the allowed direction;
- the fractional-font tier's bias stays within its rule (−0.025 px
  horizontal and +0.029 px vertical now);
- cache on equals cache off; measure equals arrange; edges abut; track
  sums plus gaps equal the content box; frame-owned params; `fragment`
  keeps the a11y order;
- all 152 tests pass on LDC and DMD;
- the fuzzer runs clean on a fresh seed range after the last fix.

## Do not

- Build round 4's alternatives (Grid in core, a narrow per-axis subgrid
  record, bounded layout-time materialisation). If a measurement shows what
  one would cost or save, write it down in NOTES.
- Trade compliance for speed, or relax a tolerance.

## Mechanics

- **Worktree:** `~/code/repos/mine/sparkles-ui-q9-round3`, branch
  `proto/ui-q9-round3`, based on `main` (round 2 merged as `#795`, the
  viewer resync as `#796`).
- **Running:** `./run.sh '<cmd>'` from this directory enters the repo's dev
  shell. Tests: `./run.sh 'dub test --compiler=ldc2 --skip-registry=all'`,
  and the same with `dmd`; add `-- -i fixtures` for the corpora.
- **Commits:**
  - commit at each milestone, each fix its own commit;
  - conventional commits with the body wrapped at 80 columns;
  - end each message with
    `Claude-Session: https://claude.ai/code/session_01GjeACHp9tKLDWjt1Wbe7qH`,
    and no Co-Authored-By;
  - the hooks must pass; never `--no-verify` or SKIP past a real failure;
  - stage new files before any flake build;
  - do not push to GitHub, and do not touch other branches.
- **Host:** this machine is low on memory.
  - Run benchmarks, profiles and the corpora on pc2-local: 32 cores,
    60 GiB; `ssh pc2-local` has a fish login shell, so wrap commands in
    `bash -lc "…"`. Push the branch to
    `ssh://pc2-local/home/petar/code/repos/mine/sparkles`, then
    `git worktree add` there. Long jobs run under
    `systemd-run --user --unit=<name> --collect <script>`. Never
    `pkill -f` a pattern that matches your own command line.
  - Run any local dub or nix build under
    `flock /tmp/claude-1000/ui-q9-r3-build.lock <cmd>`, one at a time.
  - Remove your pc2-local worktree and branch when you finish.
- **Dev shell:** never start `nix develop` with a cwd under
  `/home/zlx/code/tmp`.
- **Code:** keep `@safe pure nothrow @nogc` on hot paths. Commit no build
  outputs; bench logs go in `results/`.

## Output

- **`NOTES.md`:** a "Round 3" section above round 2's, with:
  - the re-baselined table, before and after, per case;
  - the profile breakdown per Grid phase;
  - each fix, with its numbers;
  - each gap left open, with its explanation;
  - the decisions on open questions 2–4 and the line-budget measurement;
  - round 4's inputs observed here.
- **Reply:** at most 70 lines: the table, the fixes, what is still open and
  why, the invariants' state on both compilers, and the commits.
