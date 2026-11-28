# UI-Q9 Q2: lengths evaluated by layout, CSS Grid as a custom layout, subgrid

This is a throwaway prototype built on the UI-Q9 geometry prototype. It is a
copy of [`../ui-q9-geometry/`](../ui-q9-geometry/README.md), which is
untouched; Q9's notes are that directory's README.

The prototype tests the proposed UI-Q9 Q2 design:

- **(a)** Fit-dependent structure: build every candidate, and layout hides what
  does not fit. This already existed; it now also runs inside a grid cell.
- **(b)** Breakpoints, read from `ui.surface` while building.
- **(d)** A plain-data `Len` that layout evaluates.
- Utopia type and space scales held in the theme.
- `Grid`, a custom layout: CSS Grid Level 2 track sizing and placement.
- **Subgrid**, done through a new core mechanism: cross-element
  _participation_. Size groups are re-expressed with the same mechanism.

Everything is `@safe pure nothrow @nogc` and runs on the patched toolchain
(built first on `sparkles-lazy-variadic-toolchain` at `a42bf923`, now the
repository's own dev shell).

## The answer in brief

- **The design works, and it is correct from frame one.** In the same frame,
  each fluid card is measured at the type size and padding of its own width.
  This holds on every frame of the 320 → 1600 px sweep (1,281 frames, 1 px
  steps) and the 40 → 200 cell sweep. Grid tracks match the CSS answers worked
  by hand. Subgrid rows line up across cards, and a subgrid form lines up its
  label column at the same x as the size-group form. Results are identical on
  LDC and DMD (67/67 tests pass on both), and identical with the intrinsic
  cache on or off.
- **The three proposed protocol additions are necessary but not sufficient.**
  The intrinsic queries, the baseline out-field and participation all had to
  be built, plus five more:
  1. A containment boundary: `container: true`, plus `ctx.enter`. Without it
     "basis container" is either circular or lagged.
  2. Handles to a participant's _children_, so a host can size them.
  3. Host → participant publishing, which invalidates the participant's caches.
  4. Re-entrant stack scratch.
  5. `heightDefinite()` (CSS definiteness).

  Also, `measure` becomes recursive, so the `AUT23` fit value computed at
  close stops being authoritative wherever a fluid length or a size group
  sits below.

- **The intrinsic cache is mandatory, not an optimisation.**
  - Without it, nested grids cost exponentially more: computed queries go
    119 → 330 → 797 → … → 33,108 for depth 1 → 8, about ×2.1 per level. That
    is worse than the quadratic the brief expected.
  - With it, the cost is linear: 33 → 145, 16 per level. At depth 6 that is
    463 k instructions per frame against 11.07 M.
- **Cost: a grid page costs about 2× the equivalent rows/columns page in
  layout, and subgrid about 4–5×.**
  - Dashboard, 1280 px: layout 140 k instructions against 62 k for nested
    rows and columns; the full frame is 13 µs against 9 µs.
  - Subgrid form: 386 k against 96 k for the same form on a size group.
  - Twelve subgrid cards: 551 k against 138 k for plain auto-fit cards.
  - The main cause is that every grid solves twice (measure and arrange) and
    a subgrid host re-solves its participants. A per-element layout memo
    between `measure` and `arrange` would remove about half of it.
  - A fluid `Len` costs about 23 extra instructions per field. A theme token
    costs about 66.
- **Quantise text sizes.** At ¼ px the shaping cache misses 0.37 times per
  frame over the sweep (99.0% per-frame hit rate, 470 entries). Unquantised
  (1/64 px) it misses 4.0 times per frame (89.3%, 5,168 entries).
- **Recommendation:**
  - Adopt (d), with _container-query_ semantics, meaning containment, not
    "each measure's constraints".
  - Ship Grid as a library layout **outside the core kinds**, as a separate
    module or library on the public protocol.
  - Put the generic mechanisms into the core.
  - Implement `Sizing.group` on participation, keeping the spelling.
  - Amend `AUT23`, `AUT33`, `AUT35`–`AUT37`, `AUT40` and the sentence "Grids
    are not a custom layout" (details below).

## What was built

| file                       | what                                                                                                                                                                                                                                                                                                                                                                            |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/fluid.d`              | `Len`, `Basis`, Utopia `TypeScale` → `Theme` (8 type steps, 9 space tokens, pairs), `resolve64`, quantisation, both rounding rules (cumulative edges, largest remainder). 225 code lines.                                                                                                                                                                                       |
| `src/uicore.d`             | The core, extended. Additions are tagged `Q2:` (87 tags, about 815 added non-comment lines; detailed below).                                                                                                                                                                                                                                                                    |
| `src/grid.d`               | `Grid`: tracks (px, %, fr, `minmax`, `fit-content`, auto, min-content, max-content, fluid `Len`), `repeat(auto-fill / auto-fit, …)`, lines, spans, negative lines, named areas, sparse and dense auto-placement in row and column flow, gaps, `justify-` and `align-items` / `-self` / `-content`, first-baseline alignment, subgrid in either or both axes. About 1,390 lines. |
| `src/q2_pages.d`           | The pages, listed below.                                                                                                                                                                                                                                                                                                                                                        |
| `src/q2_tests.d`           | 22 oracles.                                                                                                                                                                                                                                                                                                                                                                     |
| `src/q2_report.d`          | Counts printed from a test (`-i q2.report`): queries, shaping cache, per-page counters, record sizes.                                                                                                                                                                                                                                                                           |
| `src/q2_bench.d`           | Frame benchmarks and layout-only benchmarks (`-i ui.q2`).                                                                                                                                                                                                                                                                                                                       |
| `src/q9_a.d`               | One change: `OverflowRow.intrinsic`. A hide-by-layout row has to report its min-content as "»" alone.                                                                                                                                                                                                                                                                           |
| `results/q2-ldc-{1,2}.txt` | Two bench runs. `results/q9-on-q2-core-ldc.txt` is Q9's benches on the Q2 core.                                                                                                                                                                                                                                                                                                 |
| `out/test-{ldc,dmd}.txt`   | Test logs, including the printed report.                                                                                                                                                                                                                                                                                                                                        |

The pages in `src/q2_pages.d`:

- the fluid card (container basis) and the surface card (Utopia tokens);
- the breakpoint `shell`;
- the dashboard on `Grid` (areas, `fit-content`, an auto-fit KPI grid, an
  overflow toolbar in the head cell), and the same page as nested rows and
  columns;
- the subgrid form and the size-group form;
- subgrid card rows;
- the auto-fit fluid-card grid;
- the toolbar in a grid cell;
- nested grids and nested subgrids.

Commands, from this directory (`run.sh` enters the repository's own dev shell,
whose compilers carry the lazy-variadic `scope` fix since PR #773):

```bash
./run.sh 'dub test --compiler=ldc2 --skip-registry=all'   # 67 passed (out/test-ldc.txt)
./run.sh 'dub test --compiler=dmd  --skip-registry=all'   # 67 passed (out/test-dmd.txt)
./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i q2.report'   # the counts below
./run.sh 'dub run -c demo --compiler=ldc2 --skip-registry=all'   # = ../ui-primitives/out/demo-ldc.txt
./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i ui.q2 --bench --perf --group-by=case'
```

Re-run in the repository on 2026-11-28 (`origin/main` at `013c2fa51`): 67
passed on LDC and on DMD, and the `-b bench` build passes its tests. The `demo`
configuration now also excludes the `q2_*` test and bench modules (it did not
build before); its output is byte-identical to
`../ui-primitives/out/demo-ldc.txt`. The bench tables in `results/` were not
re-measured.

## Test results

There are 67 tests, and all pass on LDC and on DMD:

- the 43 inherited tests (Q9's and the primitives');
- 2 in `fluid.d`;
- 21 oracles in `q2_tests.d`;
- the report.

The report's numbers are byte-identical between the two compilers, because
fixed point is used everywhere. The oracles:

| test                                                     | asserts                                                                                                                                                                                                                                                                |
| -------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `q2.fluid.lerpAndUtopia`                                 | Fluid interpolation and clamping. Utopia step 2 = 16·1.2² → 20·1.25². "s-l" = 16 → 40 px. Terminal "s-l" = 1 → 2 cells.                                                                                                                                                |
| `q2.fluid.rounding.edgesVsLargestRemainder`              | Both rules keep the total. On the 0.4×5 + 0.6×5 case, edges stay within ½ and largest remainder drifts the middle edge by 2.                                                                                                                                           |
| `q2.card.container.frameOneAndResize`                    | On frame 1, cards at 300 and 980 px have size 19.5 and 28 px, padding by their own width, and text measured at that size. The next frame the container grows to 500 and the card follows in that same frame, with the surface unchanged.                               |
| `q2.card.surface.followsTheSurfaceNotTheCard`            | The card width is fixed at 300 while the surface is 320, 780, 1240 or 1600: type step 2 and "s-l" padding follow the surface.                                                                                                                                          |
| `q2.breakpoint.atBuildFromTheSurface`                    | The shell is stacked at 899 px and side by side at 900.                                                                                                                                                                                                                |
| `q2.grid.tracks.fixedAndFr`                              | `10px 1fr 2fr`, 40 wide, gap 1 → 10, 9, 19 (edges 10, 19.33 → 19, 38).                                                                                                                                                                                                 |
| `q2.grid.tracks.frWithMinContentFloor`                   | `1fr 1fr` in 20 with a 14-wide min-content item → [14, 6] (§12.5.4 floor, then §12.7.1 restart).                                                                                                                                                                       |
| `q2.grid.tracks.spanningItem.salasExample`               | The spec's "infinitely growable" example → [10, 90], not [45, 55]. This holds at max-content (intrinsic width 100) and at a definite 100.                                                                                                                              |
| `q2.grid.tracks.autoFitCollapsesAutoFillKeeps`           | `repeat(…, minmax(10, 1fr))` in 45 with gap 1. auto-fit: 2 items at 22 + 22 (empty tracks and their gutters collapse). auto-fill: 11, 10, 11, 10.                                                                                                                      |
| `q2.grid.tracks.fitContentAndPercent`                    | `fit-content(8) 1fr` → [8, 22], and the item wraps to 3 lines. `25% 1fr` → [10, 30].                                                                                                                                                                                   |
| `q2.grid.placement.sparseVsDense`                        | span 3, span 3, span 1 in 4 columns: sparse puts C at (1,3), dense at (0,3). Column flow fills a column first.                                                                                                                                                         |
| `q2.grid.placement.areasAndNegativeLines`                | `"a a b" / "c c b"`: `b` spans both rows. `1 / -1` in an implicit row spans the explicit columns.                                                                                                                                                                      |
| `q2.grid.tracks.rowsTakeTheTallestAndBaselinesAlign`     | An auto row is its tallest item. 32 px and 16 px text in a baseline row: the baselines are equal and the row is 40.                                                                                                                                                    |
| `q2.subgrid.cards.rowsAlignAcrossCards`                  | At 700, 1000 and 1400 px: title bottoms, body tops and action bottoms are equal across cards. What each card is handed equals the parent's three row sizes. Row 0 equals the by-hand maximum over the cards of (inset + title measured at that card's size and width). |
| `q2.subgrid.form.labelColumnAlignsLikeASizeGroup`        | Every label at x = inset, every value at inset + widest label + gap, matching the size-group form exactly.                                                                                                                                                             |
| `q2.sizeGroup.participation.scopedAndFitAncestorCorrect` | Two `sizeScope` forms get different label widths. A `fit` column of group members is the group width, which fixes Q9's caveat.                                                                                                                                         |
| `q2.sweep.gui.320to1600.noLag`                           | 1,281 frames. Every frame checks: the column count (`(W+gap)/(260+gap)`, capped at 6); every card the floor or ceiling of exact; total = container; title and body sizes resolved at _this frame's_ card width, with text measured at that size.                       |
| `q2.sweep.terminal.40to200.noLag`                        | The same on cells: fixed type (`font64 == 0`), padding rounded to cells, total = container.                                                                                                                                                                            |
| `q2.rounding.edgesStayPutLargestRemainderDrifts`         | Five uneven fr tracks, W = 40 … 400, under both rules. Each track is the floor or ceiling of exact, and total = W. Edges: every edge within ½. Largest remainder: an edge drifts by more than ½. Under both, some track shrinks by 1 as W grows.                       |
| `q2.determinism.sameInputSameLayout`                     | The same frame twice, after another width, and with the cache off: one layout hash.                                                                                                                                                                                    |
| `q2.grid.cell.overflowToolbarHidesByTrackWidth`          | Hide-by-layout in a `1fr` cell, at 400, 600, 700 and 900 px. Exactly the buttons that fit the track are shown (worked by hand from the track width), and hidden ones leave the Tab order.                                                                              |
| `q2.cache.nestedGrids.sameLayoutFewerQueries`            | Nested grids and subgrids at depths 1, 3 and 5 give the same layout with the cache on and off.                                                                                                                                                                         |
| `q2.dashboard.frameOne.areas`                            | Areas, `minmax(160, max-content)` nav, `fit-content(320)` side, the `fr` row filling the definite height, and nav spanning rows 2 and 3.                                                                                                                               |

## Cost

All numbers come from LDC with `-b bench` (`-O3 -mcpu=native`, assertions
kept) and perf counters. Each is the median of the two runs, which agreed
within 1%. _Frame_ means reset + build + layout + paint + commit. _Layout_
means `layOut` alone on the built frame. "instr/node" is instructions per
iteration divided by nodes. The host has 32 cores and a load average of 2.6–3.5.
Instruction counts are reliable; times are coarse below 10 µs.

### Grid against the equivalent nested rows and columns

| page (GUI, 1280 px)              | nodes | frame µs | frame instr (/node) | layout µs | layout instr (/node) |
| -------------------------------- | ----- | -------- | ------------------- | --------- | -------------------- |
| dashboard, rows/columns          | 78    | 9        | 152 k (1.95 k)      | 3         | 62 k (0.80 k)        |
| dashboard, **Grid**              | 74    | 13       | 229 k (3.10 k)      | 7         | 140 k (1.90 k)       |
| dashboard, Grid, no cache        | 74    | 14       | 256 k               | 8–9       | 168 k                |
| form, size group                 | 58    | 5        | 96 k (1.65 k)       | —         | —                    |
| form, **subgrid** fieldsets      | 48    | 22       | 386 k (8.0 k)       | —         | —                    |
| form, subgrid, no cache          | 48    | 29       | 507 k               | —         | —                    |
| 12 cards, plain auto-fit         | 38    | 8        | 138 k (3.6 k)       | —         | —                    |
| 12 cards, **subgrid rows**       | 98    | 32       | 551 k (5.6 k)       | —         | —                    |
| 12 cards, subgrid rows, no cache | 98    | 41       | 722 k               | —         | —                    |
| 24 fluid cards, auto-fit         | 74    | 15       | 259 k (3.5 k)       | 8         | 158 k (2.13 k)       |
| 24 fluid cards, no cache         | 74    | 21       | 388 k               | 15        | 288 k                |
| 24 fluid cards, terminal 120     | 74    | 12       | 197 k (2.66 k)      | 7         | 120 k (1.63 k)       |

### The quadratic case: nested grids and nested subgrids

The pages are terminal, 120 cells. Each level has a label, a wrapping
paragraph and the next grid. The subgrid nest subgrids the columns of the
level above.

| nesting | depth | nodes | cached: queries / computed | uncached: computed | measure calls, cached / uncached | max measure depth | frame instr, cached / uncached |
| ------- | ----- | ----- | -------------------------- | ------------------ | -------------------------------- | ----------------- | ------------------------------ |
| grid    | 2     | 11    | 127 / 49                   | 330                | 16 / 51                          | 3                 | 180 k / 473 k                  |
| grid    | 4     | 17    | 229 / 81                   | 1,784              | 30 / 307                         | 5                 | 321 k / 2.50 M                 |
| grid    | 6     | 23    | 331 / 113                  | 7,958              | 44 / 1,419                       | 7                 | 463 k / 11.07 M                |
| grid    | 8     | 29    | 433 / 145                  | 33,108             | 58 / 5,979                       | 9                 | —                              |
| subgrid | 2     | 11    | 79 / 59                    | 102                | 9 / 15                           | 3                 | 140 k / 188 k                  |
| subgrid | 4     | 17    | 157 / 125                  | 204                | 20 / 35                          | 5                 | 283 k / 394 k                  |
| subgrid | 6     | 23    | 259 / 215                  | 338                | 35 / 63                          | 7                 | 471 k / 671 k                  |
| subgrid | 8     | 29    | 385 / 329                  | 504                | 54 / 99                          | 9                 | —                              |

- **Uncached nested grids are exponential.** Every level asks its child for
  min-content, max-content and a height at each width it tries, and each of
  those re-solves the child, which asks _its_ child … about 2.1× per level.
- **Subgrids are cheaper uncached** because the host expands a subgrid's
  children itself instead of measuring the subgrid as a black box. But with
  the cache, subgrids save less: a publish invalidates the participant's
  subtree cache whenever the tracks it was handed change.
- **Recursion depth equals nesting depth + 1.** `measure` is now re-entrant:
  one `Child` scratch and one stack-scratch frame per level. The prototype
  allows 48 levels and asserts beyond that.

### Per-frame counters on the pages

| page                      | nodes | lengths resolved | rebases | publishes | cache invalidations | min / max / height queries | computed | measure calls |
| ------------------------- | ----- | ---------------- | ------- | --------- | ------------------- | -------------------------- | -------- | ------------- |
| dashboard (Grid)          | 56    | 87               | 6       | 0         | 6                   | 11 / 38 / 55               | 72       | 5             |
| dashboard (rows/columns)  | 59    | 73               | 6       | 0         | 6                   | 0 / 24 / 59                | 51       | 2             |
| 24 fluid cards (GUI)      | 74    | 254              | 24      | 0         | 24                  | 0 / 100 / 147              | 122      | 1             |
| 24 fluid cards (terminal) | 74    | 156              | 24      | 0         | 24                  | 0 / 0 / 147                | 74       | 1             |
| form, subgrid             | 48    | 39               | 0       | 12        | 6                   | 102 / 106 / 144            | 279      | 11            |
| form, size group          | 58    | 23               | 0       | 0         | 0                   | 0 / 10 / 95                | 58       | 0             |
| 12 subgrid cards          | 98    | 208              | 12      | 12        | 24                  | 204 / 204 / 159            | 458      | 1             |

There is one rebase per container per frame. A container is re-resolved
only when it is measured or arranged at a new width.

### What one fluid length costs

1,000 lengths resolved in a loop: fixed 27.5 instructions each, fluid 50.9
(+23), theme token 93.0 (+66). One fluid field costs under a nanosecond, and
a token about 2 ns. Even the heaviest page (24 fluid cards, 254 resolutions
per frame) spends about 4% of its frame there.

### Q9's pages on the Q2 core, against Q9's own core

| Q9 case (option A)    | Q9 core instr | Q2 core instr | Δ    |
| --------------------- | ------------- | ------------- | ---- |
| 1 toolbar-30          | 63.7 k        | 70.4 k        | +11% |
| 2 tooltips-200        | 481 k         | 529 k         | +10% |
| 3 showMore-100        | 462 k         | 523 k         | +13% |
| 4 panels-100          | 788 k         | 890 k         | +13% |
| 5 autoScroll-100      | 124 k         | 159 k         | +28% |
| 6 virtual-1e5         | 112 k         | 130 k         | +15% |
| 9 sticky-20x50        | 946 k         | 1.15 M        | +22% |
| 10 diagram            | 489 k         | 531 k         | +8%  |
| 11 form-3x10 (groups) | 95.7 k        | 127 k         | +33% |

That is a tax of +8% to +33% instructions on pages that use none of Q2.
Where it comes from:

- the per-element measure cache (36 B, re-initialised each frame);
- `fitWOf` indirection and statistics counters;
- `NodeRec` growing from 192 to 232 B;
- size groups becoming queries.

Times are noisier: 44 → 56 µs on panels, because of load. A real core would
make the cache a tag check on a hot field.

Q9's pages ran 984 instructions per node (panels). Grid pages run 1.9 k per
node in layout (3.1 k per frame), and subgrid pages 5.6–8 k per frame.

### The shaping cache under a resize sweep

The sweep is 320 → 1600 px in 1 px steps, with 24 fluid cards plus 12
subgrid cards, about 36 distinct (text, size) uses per frame. The cache is a
retained map from (text hash, size) to measured extents. "Hit rate per frame"
counts each key once per frame, the way a backend that keeps shaped runs for
the frame would ask.

| size quantum   | misses per frame | hit rate per frame | entries after the sweep | hit rate, all lookups |
| -------------- | ---------------- | ------------------ | ----------------------- | --------------------- |
| none (1/64 px) | 4.03             | 89.3%              | 5,168                   | 99.24%                |
| 1/16 px        | 1.43             | 96.1%              | 1,826                   | 99.73%                |
| **¼ px**       | 0.37             | 99.0%              | 470                     | 99.93%                |
| ½ px           | 0.19             | 99.5%              | 248                     | 99.96%                |
| 1 px           | 0.10             | 99.7%              | 131                     | 99.98%                |

Widths here are whole pixels, which already quantises the lerp somewhat. A
host resizing in fractional pixels would miss on every fluid text of every
frame without quantisation. ¼ px is invisible, and it bounds the cache at
(texts × the type range ÷ ¼ px).

## Architecture implications, item by item

### Node record

`NodeRec` grows from 192 to 232 B. The new fields:

- `end`: the subtree's pre-order end. It gives O(1) subtree ranges for cache
  invalidation.
- `basisNode`: the nearest container, itself included.
- `lens`: a side-table index.
- `host`, `pub`: participation.
- `basisW`: the width a container's lengths were last resolved at.
- `font64`: the resolved text size.
- five flags: `container`, `provisional`, `words`, `nowrap`, `sizeScope`.

Layout reads these as hot fields: `provisional`, `container`, `basisNode`,
`end`, `font64` and the two wrap flags. Cold, and better as side tables:

- `lens` → `LenRec`, 112 B per element that has lengths (five `Len`s plus a
  text hash);
- `host` and `pub` → `PartRec`, `PubRec`;
- the per-frame `ICache`, 36 B per element: two intrinsic widths, plus two
  height-for-width entries with baselines.

Under `§9`'s deferred hot/cold split this lands naturally: about 20 B hot,
the rest in side tables.

### Layout pass structure

- **No new pass.** The order stays build → layout (top-down `arrange`) →
  overlays → paint → commit.
- **`measure` becomes recursive and repeated.** One grid solve asks each item
  for min-content and max-content (columns), then a height at its column
  width (rows), plus a baseline when baseline-aligned. A grid solves at
  least twice per frame (in its parent's `heightFor`, then in `arrange`),
  and more when an ancestor asks its min- or max-content.
- **Recursion depth equals nesting depth.** Each level has its own `Child`
  scratch and stack-scratch frame, so scratch must be a non-moving stack.
- **Order matters, and the core enforces it.** A container is re-resolved
  (`rebase`) before its children are measured at a width (`heightFor`,
  `ctx.enter`) or arranged. A host publishes to a participant before asking
  its height, so the participant's own `measure` reads the host's tracks.
  Republishing changed data, or rebasing at a new width, invalidates the
  subtree's cache range `[n, end)`.
- **The close-time `measure` is skipped for provisional boxes.** Measuring
  an unbounded grid at close resolved every card at a width it never got.
  That cost 24 extra rebases and invalidations per frame on the 24-card page.

### Layout protocol

These are the `LayoutCtx` additions, verbatim from `src/uicore.d`. Bodies
are elided; every member is `scope @safe pure nothrow @nogc`.

```d
int minContent(size_t i);  int maxContent(size_t i);   // (1) intrinsic, cached per frame
int baselineFor(size_t i, int w);                      // (2) first baseline from the top
int resolve(in Len l);  int resolve64(in Len l);  int basisW();   // lengths in params
bool heightDefinite();  Rounding rounding();
T[] alloc(T)(size_t n);                                // re-entrant stack scratch (@trusted contract)
// (3) participation: handles to a participant's children
Elem selfElem();  Elem kid(size_t i);  size_t countOf(Elem);  Elem kidOf(Elem, size_t j);
bool floatingOf(Elem);  LayoutData dataOf(Elem);  Pad insetOf(Elem);
int minContentOf(Elem);  int maxContentOf(Elem);  int heightForOf(Elem, int w);  int baselineOf(Elem, int w);
int fixedWOf(Elem);  int fixedHOf(Elem);
bool participantOf(Elem e, Elem host);  const(P)* paramsOf(P)(Elem e);
void enter(Elem e, int outerW);                        // establish e's container basis before querying its children
void publish(Elem e, scope const(int)[] data);         // host → participant (invalidates e's caches on change)
const(int)[] fromHost();                               // participant ← host
```

The layout-type side, all detected by introspection:

- `measure` may return `Measured {w, h, baseline}`, or `Size` as before.
- `static int intrinsic(in L, Intrinsic which, kids, ctx)` answers
  min-content and max-content.
- `alias Host = L2;` together with `static bool participates(in L)` makes a
  layout join its nearest `L2` ancestor.
- `enum rawKids = true;` tells the core not to precompute `Child.fitW/fitH`.

### Are the three additions exactly sufficient?

**No.** Each of the three was necessary:

- **Intrinsic queries.** Without min-content there is no CSS floor, no
  `minmax(auto, …)`, no auto-fit that works and no Salas example. The
  hide-by-layout toolbar had to _declare_ its min-content ("»" alone), or the
  `1fr` cell holding it was floored at its full width.
- **The baseline out-field.**
- **Participation.**

Five more were needed:

1. **A containment boundary.** `Lay.container`, the `rebase` the core does
   at `heightFor` and `arrange`, and `ctx.enter` for a host. "Resolve against
   the constraints `measure` receives" is not enough: the card's padding
   depends on its width, and its text's size must follow the _card_, not the
   text's own available width. The card's intrinsic width then cannot depend
   on its content (CSS `container-type: inline-size`), or the query is
   circular.
2. **Handles to grandchildren.** The host sizes the participant's children:
   their contributions, their placement in the participant's local grid, and
   the participant's inset.
3. **Publish down, with invalidation.** The host's tracks must reach the
   participant during the host's _measure_, not only at arrange. A form
   fieldset's height depends on the columns it is handed. Changed data must
   invalidate the participant's subtree cache.
4. **Re-entrant scratch.** `ctx.ints` (one request per `arrange`) cannot
   serve a measure that recurses.
5. **Definiteness.** `heightDefinite`, so `fr` rows fill a definite height
   and do not stretch an auto one.

One more is desirable: a **per-element layout memo** between `measure(w)`
and `arrange(w)`. Grid recomputes its solve in `arrange`; caching it is
about half of Grid's cost.

The per-frame intrinsic cache itself is a core facility (`LAY13`'s
`(node, axis, forSize)` key). It is not visible in the protocol, but it is
mandatory.

### Element store

The store is unchanged: no geometry, as Q9 decided. The core gains one
retained structure, the **shaping cache**: (text hash, quantised size) →
extents. A container's `basisW` is per frame. Nothing a component reads
depends on the last frame.

### Memoisation and subtree reuse

- **Build memo** (splicing last frame's subtree when its key is unchanged):
  - Participation and the container basis are resolved from the _open
    stack_ at build. A spliced subtree must therefore replay its joins
    (`PartRec`, `host`, `basisNode`) against the current ancestors. That
    costs O(participants), and the memo key does not, and should not,
    include the host.
  - A subtree with surface-relative lengths or theme tokens must include the
    surface width and the theme in its key, or resolve those lengths at
    splice.
- **Layout reuse** (keeping last frame's geometry of a subtree whose
  constraints are unchanged):
  - **Defeated for participants.** A subgrid's layout depends on what its
    host publishes, and its children feed the host's track sizing, so the
    host never treats it as a black box.
  - Reusing it would need the key to include the published data, and the
    host's sizing to still read the children's contributions. The cached
    intrinsic values can serve that, but the reuse is shallow.
  - Containers are the opposite: containment makes their width
    content-independent, so `(container, width)` is a good reuse key.

### The single top-down build

The invariant holds. No element is added after the root closes, and no
layout builds. Participation needs exactly what a single top-down build
provides: when an element opens, its ancestors are the open stack, so
"nearest ancestor of a kind" is a stack walk. Breakpoints read
`ui.surface`, which the host sets before `frame`.

### The children stack

The stack is unchanged. `close` now also:

- reads its children's `provisional` flags and sets its own;
- records `end`;
- gives a container its content-independent fit width.

It still writes only the closing record (`AUT22`). The cost is that
**`AUT23`'s fit size at close is provisional** for any element with a
container-relative length or a size-group member below it. Layout queries
`fitWOf` (min/max-content, cached) instead.

### Authoring ergonomics

Below is the Grid params API, verbatim, then two components that use it. The
cell helpers are `cell(col:, row:, colSpan:, rowSpan:, colEnd:, rowEnd:,
justify:, align_:)` and `area("name")`. Track helpers: `px`, `len(Len)`,
`pct`, `fr`, `autoTrack`, `minContent`, `maxContent`, `fitContent(Len)`,
`minmax(fnPx(…), fnFr)`.

```d
struct Grid
{
    const(Track)[] cols, rows;            // grid-template-columns / -rows
    AutoRepeat colRepeat, rowRepeat;      // the one auto-repeat per axis
    Track autoCols, autoRows;             // grid-auto-columns / -rows (auto)
    const(string)[] areas;                // grid-template-areas: "a a b", "c c b"
    Len colGap, rowGap;                   // gaps (px, fluid or tokens)
    Flow flow;
    GA justifyItems, alignItems;
    Content justifyContent, alignContent;
    bool subCols, subRows;                // grid-template-columns/-rows: subgrid

    /// Q2:participation: a subgrid joins its nearest `Grid` ancestor.
    alias Host = Grid;
    static bool participates(in Grid p) @safe pure nothrow @nogc => p.subCols || p.subRows;
    /// Children's fit sizes are not read: the grid asks min/max-content itself.
    enum rawKids = true;
    static Measured measure(...);  static int intrinsic(...);  static void arrange(...);
}

static immutable Track[3] dashCols = [minmax(fnPx(160), fnMaxContent), fr(), fitContent(Len.px(320))];
static immutable Track[3] dashRows = [autoTrack, fr(), autoTrack];
static immutable string[3] dashAreas = ["head head head", "nav main side", "nav foot foot"];
static immutable Track[1] kpiRepeat = [minmax(fnPx(200), fnFr)];

Grid dashGrid() => Grid(cols: dashCols, rows: dashRows, areas: dashAreas,
    colGap: space(Space.s, Space.l), rowGap: space(Space.s, Space.m));
Grid kpiGrid() => Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, kpiRepeat), colGap: space(Space.xs, Space.s),
    rowGap: space(Space.xs, Space.s));

Node dashboard(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] tools = null,
    scope const(string)[] nav = null, scope const(Field)[] kpis = null, scope const(string)[] events = null)
    => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), custom: ui.layout(dashGrid()), children:
        ui.box(layout: Lay(dir: Dir.row, gap: 8, w: Sizing.grow), data: area("head"), sem: Sem(role: Role.toolbar),
            children:
            ui.text(text: "Operations", slot: Slot.heading, wrap: Wrap.none, size: step(3)),
            ui.overflowToolbar(items: tools)),
        ui.box(layout: Lay(dir: Dir.column, gapL: space(Space.xs2)), data: area("nav"), sem: Sem(role: Role.list),
            children: nav.toUi(ui).mapByIndex!(n => ui.text(text: n, wrap: Wrap.none))),
        ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(kpiGrid()), data: area("main"), children:
            kpis.toUi(ui).mapByIndex!(k => ui.fluidCard(title: k.value, body: k.label))),
        ui.box(layout: Lay(dir: Dir.column, gapL: space(Space.xs2)), data: area("side"), children:
            events.toUi(ui).mapByIndex!(e => ui.text(text: e, wrap: Wrap.words, size: step(-1)))),
        ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), data: area("foot"), children:
            ui.text(text: "All systems nominal", slot: Slot.dim, size: step(-1))));

// subgrid rows: a card spans three of the row grid's tracks and adopts them
Grid cardRowGrid() => Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, cardRepeat), colGap: space(Space.s),
    rowGap: Len.px(0));
Grid cardGrid() => Grid(subRows: true);

private Node alignedCardsWith(ref Ui ui, in CardScale s, scope const(CardData)[] cards)
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(cardRowGrid()), children:
        cards.toUi(ui).mapByIndex!(c => ui.box(layout: Lay(w: Sizing.grow, container: true, padX: s.padX,
            padY: s.padY), border: 1, bg: Slot.surface, custom: ui.layout(cardGrid()), data: cell(rowSpan: 3),
            sem: Sem(role: Role.group), children:
            ui.text(text: c.title, slot: Slot.heading, wrap: Wrap.words, size: s.title, data: cell(align_: GA.end)),
            ui.text(text: c.body, wrap: Wrap.words, size: s.body, data: cell(align_: GA.start)),
            ui.box(layout: Lay(dir: Dir.row, gap: 8), data: cell(align_: GA.end), children:
                c.actions.toUi(ui).mapKeyed!(a => a.key, a => ui.button(label: a.label))))));
```

What works well in the API:

- Track lists are `static immutable` arrays. The params are plain data
  holding slices, so a page's grid is a constant.
- A subgrid is one flag; joining the parent is automatic.
- Fluid lengths drop straight into `Lay` (`padX`, `padY`, `gapL`,
  `Sizing.fixed(Len)`) and `text(size:)`.

Where it chafes:

- **Placement data is packed into `LayoutData`'s four ints**, and area names
  are reduced to a 32-bit hash.
- **An item is a child.** A label/value pair cannot be one component; the
  form builds two keyed runs and uses `rowDense`. CSS has `display:
contents`; here, a component returning two siblings needs splicing.
- **Under sparse flow the two runs mis-pair.** The values land below the last
  label, as they would in CSS. Authors will trip on this.
- **Authoring the layout itself is hard.** `Grid` is about 1,400 lines, and
  getting `distribute` right took the spec text open beside it. That is
  library code, written once. An ordinary custom layout author touches only
  `measure`, `arrange` and optionally `intrinsic`.

### Backends

The core is the same integer engine on both backends; the unit is a pixel on
GUI and a cell on a terminal.

- **Text type:** fluid on GUI, where the text size is in 1/64 px quantised to
  ¼. A no-op on the terminal (`font64 == 0`, one cell per code point).
- **Space:** in px on GUI. On the terminal, space tokens come from a
  cell-based theme (40 → 200 columns) and round to whole cells.
- **Tracks:** fixed point inside the solve, then rounded per grid to whole
  units, **by cumulative edges on both backends**. Largest remainder keeps
  the total but lets an edge drift (2 cells in the 0.4/0.6 case). Both rules
  let a track shrink by one as the container grows. Edges, which Taffy also
  uses (`src/compute/mod.rs:391–393`), is the rule to specify.
- **`AUT40`** says "integer … in cells". It must say "in the backend's unit",
  and state the rounding rule.

### What moves into the theme

- The Utopia type scale: 8 steps, min/max base and ratio, and the min/max
  viewport.
- The space scale: 9 tokens plus pairs.
- The text-size quantum.
- A terminal theme with its own cell-based scale.

Component-local scales, like the card's 240–640 px range, are constants in
the component today. A theme could offer named _container_ scales so cards
do not hard-code them.

The theme is frame-global here (`ui.theme`). Scoped themes would need a
pointer in `Env`, which is copied into every `NodeRec` (+8 B).

## Conflicts with `docs/specs/ui/authoring.md` (PR #775)

| clause                                                                                     | conflict                                                                                                                       | proposed change                                                                                                |
| ------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------- |
| §7 last paragraph: "Grids are not a custom layout: layout.md's track sizer stays built in" | Grid is a custom layout here, on the public protocol, and that works.                                                          | Grid is a library layout. `LAY9`'s 1-D sizer can be Grid's track sizer, one implementation.                    |
| `AUT23` fit size at close                                                                  | Provisional for elements with container-relative lengths or size-group members below.                                          | "computed at close, _or marked provisional and answered by an intrinsic query during layout_".                 |
| `AUT33` `measure` returns a size                                                           | Also a first baseline. A layout may also declare `intrinsic`, `Host` / `participates` and `rawKids`.                           | Widen the signature by introspection, as Q9 already did for the context.                                       |
| `AUT35` "Each child is measured once"                                                      | Grid asks each child for min-content, max-content and heights at several widths. A host measures its participants' children.   | "measured as often as the layout asks, through the cached queries". Drop "once".                               |
| `AUT36` what `arrange` may ask                                                             | Add intrinsic, baseline, length resolution, definiteness, stack scratch, participant handles, `enter`, `publish` / `fromHost`. | Add them. Still no store, builder or text pool.                                                                |
| `AUT37` when `measure` runs                                                                | Also for min- and max-content, and re-entrantly. Not at close for provisional boxes.                                           | State both.                                                                                                    |
| `AUT40` integer cells                                                                      | Pixels on GUI. Fractions exist inside a solve (fixed point).                                                                   | "integer units of the backend; fractional sizes are rounded by cumulative edges".                              |
| `AUT27` box attributes                                                                     | Gains `container`, `Len` in `Lay`, `sizeScope`.                                                                                | Add them.                                                                                                      |
| `AUT22`                                                                                    | Holds: close writes only its own record. Side tables (`PartRec`) are appended.                                                 | No change.                                                                                                     |
| layout.md exclusions: "Full CSS Grid" and "Baseline alignment on cell targets"             | This prototype implements most of both. Baselines are a GUI need once text sizes mix.                                          | Revisit the exclusion. Keep the terminal reasoning: one cell row per line means baselines are trivially equal. |
| layout.md `LAY13` (measure cache, not started)                                             | Required, not optional.                                                                                                        | Promote to a requirement.                                                                                      |

## Deviations from CSS Grid Level 2

1. No §12.1 re-run of column sizing when row sizes change an item's
   min-content. Contributions here are width-only (no orthogonal flows, no
   aspect ratios), so the re-run would be a no-op. Taffy does it
   (`grid/mod.rs:500–638`).
2. A `%` track against an indefinite size behaves as `auto` and is not
   re-resolved afterwards.
3. Named lines exist only through areas: no `[name]` line names and no
   `span name`. Area names are 32-bit hashes.
4. No implicit tracks _before_ line 1: such lines clamp to 0. An item locked
   to a row with no free column overlaps at column 1 instead of extending
   the implicit columns.
5. The beyond-limits rule for `fit-content()` ("max-content until the
   argument, then fixed") is approximated: such a track leaves the set once
   it reaches its argument. Flex factors summing below 1 are approximated.
6. Baselines: first baseline only, row axis only, span-1 items only. Shims
   are not applied to subgrid children at arrange.
7. Subgrid:
   - Gaps are inherited; the subgrid's own gap in the subgridded axis is
     ignored.
   - During the host's _column_ sizing, a subgrid's inset uses its
     build-time padding when that padding is container-relative, because its
     width is not known yet. Row sizing calls `enter` first and is exact.
   - No line-name inheritance.
8. Items have no margins, and no `min-width` or `max-width`. The automatic
   minimum has no scroll-container exception. A non-stretched item is
   `min(max-content, area)`, not `fit-content`.
9. One auto-repeat per axis. Integer `repeat(n, …)` is written out.
   `normal` content alignment means `stretch`. `space-*` remainders go to
   the first gaps. No `safe` / `unsafe`.
10. An indefinite-height grid sizes its rows as under a max-content
    constraint, as browsers do.
11. Arithmetic is fixed point at 1/64 instead of `f32` (Taffy), and each
    grid rounds its own tracks. Positions are integers relative to an
    integer origin, so this matches rounding absolute edges.

## Comparison with Taffy

Taffy was read at [`497de49c`](https://github.com/DioxusLabs/taffy/tree/497de49c200daee81a18ce627bec98d5340ae57a), cloned for this study; the
paths below are relative to that tree.

- **Pass structure** (`src/compute/grid/mod.rs`):
  - Order: explicit grid and auto-repeat counts (281–320), placement
    (368–377), tracks (379), columns (421–437), rows (454–468), the §12.1
    re-run once per axis (500–638), then alignment (670–694) and items
    (696–790).
  - Taffy has the same shape as here, but it does the re-run.
  - Contributions are cached _per item, per track-sizing run_
    (`grid/types/grid_item.rs:90–101`, `min_content_contribution_cache` at 97) and cleared between passes. This prototype caches per element per
    frame in the core instead, so a parent's queries, a sibling grid and the
    next solve share them. Taffy also has a per-node cache.
- **Track sizing** (`grid/track_sizing.rs`):
  - `track_sizing_algorithm` (259) runs the same steps, using css-grid-1's
    numbering.
  - `ItemBatcher` (20) groups items by span, with flex-crossing items last.
  - `find_size_of_fr` (1340).
  - All in `f32` with a 1e-6 threshold. This prototype uses fixed point, so
    LDC and DMD agree bit for bit.
- **Subgrid: Taffy does not support it** (`CHANGELOG.md:1002`, "Subgrids"
  not supported). Its only mention is a spec comment at
  `grid/types/named.rs:208`. The participation mechanism here has no Taffy
  counterpart. Taffy's tree API (`LayoutPartialTree::compute_child_layout`,
  `src/tree/traits.rs:174–205`) lets a node lay out its children, not its
  grandchildren. That is exactly the gap the "handles to a participant's
  children" addition fills.
- **The cache** (`src/tree/cache.rs`): `CACHE_SIZE = 9` (line 10) measure
  entries plus one final-layout entry, with clock eviction. The key packs
  known dimensions and available space; min-content and max-content are
  just ±∞ available space. It is cleared by `mark_dirty`
  (`taffy_tree.rs:143`). Two height slots plus two intrinsic widths per
  element were enough here. Taffy's nine slots reflect flexbox and block
  asking more shapes of question.
- **Baselines:** `LayoutOutput.baselines` (`src/tree/layout.rs:313`) is the
  "first-baseline out-field". The shims are in `resolve_item_baselines`
  (`track_sizing.rs:454`), applied as extra top margin
  (`grid_item.rs:520–532`). That is the same as here.
- **Rounding:** `round_layout` (`src/compute/mod.rs:378`) rounds cumulative
  absolute edges (391–393), the rule recommended above.
- **Auto-fill and auto-fit:** `explicit_grid.rs:28` (count),
  `explicit_grid.rs:305–345` (collapse, gutters too). That matches here.

## Pros and cons

**Lengths evaluated by layout, with containers**

- ✓ Frame-correct with no lag, on frame one and through every resize frame.
  Text is measured at the size it is drawn at, in the frame it is drawn.
- ✓ A component stays pure. It names lengths and tokens (`step(2)`,
  `space(s, l)`) and reads no geometry.
- ✓ On the terminal it degrades cleanly: fixed type, cell-rounded space.
- ✗ Fit at close stops being the truth below a container or a size group. A
  real core needs both paths: an exact close-time fit and a provisional
  query.
- ✗ Re-resolving a container's subtree at each new width it is tried at: one
  rebase per container per frame on these pages, but O(subtree) each.

**Grid as a custom layout**

- ✓ It needs nothing private. With the mechanisms in place, Grid is library
  code on the public protocol, and it passes the CSS oracles.
- ✓ It replaces whole families of special layouts: forms, dashboards, card
  walls, toolbars beside titles.
- ✗ About 2× the layout cost of hand-written rows and columns. About 1,400
  lines that must track a long spec. A layout memo would recover around
  half the cost.

**Subgrid through participation**

- ✓ Exact cross-card and cross-fieldset alignment. The same mechanism
  re-expresses size groups (scoped, and with Q9's fit-ancestor caveat
  fixed), with Q9's group test unchanged and passing.
- ✗ 4–5× a size group's cost on the form. Participants defeat layout reuse.
  The host must know the participant's layout type (`paramsOf!Grid`): the
  mechanism is generic, the protocol between host and participant is not.

## Recommendation

1. **Adopt (d) with container semantics.**
   - `Basis.surface` is resolved at build.
   - `Basis.container` is resolved against the nearest `container: true`
     element's border-box width, at layout.
   - Containers have content-independent widths.
   - Text sizes are quantised to ¼ px.
   - Rounding is by cumulative edges.
2. **Grid belongs outside the core kinds**, as a library layout, for example
   a `sparkles.ui.layouts.grid` module or a `sparkles:ui-grid` sub-package
   on `sparkles:ui`'s public protocol. The core should carry:
   - the intrinsic queries with the per-frame cache (mandatory);
   - the baseline field;
   - containment and `rebase` / `enter`;
   - participation (join at build, child handles, publish with
     invalidation);
   - re-entrant scratch;
   - definiteness;
   - a layout memo.

   Let `LAY9`'s 1-D track sizer be Grid's sizer so there is one
   implementation.

3. **Replace size groups' mechanism with participation, and keep the
   spelling.** `Sizing.group(g)` joins the nearest `sizeScope` box, or the
   root. That fixes Q9's "fit ancestor undercounts" caveat and allows
   several forms per page. It costs one query per member, not a global
   table.
4. **Amend the spec clauses in the table above**, and promote `LAY13`.
5. **Re-measure** once the hot/cold split and a layout memo exist. The Q2
   tax on Q9's pages (+8–33% instructions) should mostly disappear when the
   cache check is a hot-field tag.

## Caveats

- The text model is a pixel backend at ½ em per code point: 1.25 em lines,
  baseline at 0.8 em, greedy wrap at spaces. Shaping is modelled as a scan
  of the text, so the shaping cache measures hit rates, not shaping time.
- The intrinsic cache's two height slots thrash if a layout tries more than
  two widths of one child per frame. None here does.
- `groupWidth` caches the group value for the frame. A member inside a
  container whose basis changes mid-frame would read a stale group width.
- `ctx.alloc` returns non-`scope` slices. It is the one `@trusted` promise
  a layout author relies on: the memory lives until that `measure` or
  `arrange` returns.
- Bench host: 32 cores, load average 2.6–3.5.
