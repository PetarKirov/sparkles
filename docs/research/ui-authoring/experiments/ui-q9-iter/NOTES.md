# UI-Q9 Q2: lengths evaluated by layout, CSS Grid as a custom layout, subgrid

This is a throwaway prototype built on the UI-Q9 geometry prototype
(`../ui-q9-geometry/`), by way of `../ui-q9-grid/` (the Q2 work, which round 1
started from). Q9's notes are kept here as `NOTES-q9.md`. Round 1's brief is
`BRIEF-round1.md`; round 2's is `BRIEF-round2.md`; round 3's is `BRIEF-round3.md`. Their
results are the next three sections, newest first.

## Round 3: closing round 2's performance gaps

Round 3's brief is `BRIEF-round3.md`: close every gap round 2 opened against
round 1, cut no feature, and explain any gap left. Every corpus stays at
round 2's counts, `out/` unchanged after each fix, on LDC and DMD.

**Final state (2026-12-05).** Every fuzzer failure on the fresh range is
fixed at its root with a regression test, and both fuzzers run clean over
seeds 100000–119999. The line-budget protocol is finished and on by default
(cost within noise): `#7` and `#9` pass, the in-scope skip ceiling is 0,
wpt-check-layout 3,408. Nested grids under a resize pay the cached cost, not
the no-cache one, so that acceptance stands. Q9's pages are at round 1 (−6 …
+2 %); Grid pages stay +12–23 % and subgrids +24–28 %, each the price of a
round-2 feature (accepted as round 4's input). `Lay`'s size was not changed.
163 tests on LDC and DMD.

```bash
cd docs/research/ui-authoring/experiments/ui-q9-iter
./run.sh 'dub test --compiler=ldc2 --skip-registry=all'   # 163 tests pass (round 2's 152, the viewer's 3, 7 shrunk fuzz cases, 1 line-budget)
./run.sh 'dub test --compiler=dmd  --skip-registry=all'
./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i "round1|ui.q2|ui.q9" --bench --perf --group-by=case'
dub run --single tools/bench_compare.d -- results/round3-end-r1-a-ldc.txt,results/round3-end-r1-b-ldc.txt results/round3-end-a-ldc.txt,results/round3-end-b-ldc.txt
./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i ui.resize --bench --perf --group-by=case'   # nested grids under a resize
UIQ9_FUZZ_SEED_BASE=100000 UIQ9_FUZZ_SEEDS=20000 ./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i fuzz'   # a fresh fuzz range
```

### Method

- **Re-baseline, one sitting.** Round 1 (`31770efa4`) and round 2's final
  tree, built by the same compilers (the round-3 worktree's dev shell), the
  same benchmark set, twice each, interleaved, on pc2-local (32 cores,
  shared, load about 1). Round 1 needs `259fa965c`'s benchmark-harness shim
  (the harness moved to case structs after it); it is cherry-picked for the
  measurement only. Round 1's own numbers reproduce its recorded ones
  (toolbar 82.3 k, panels 1.19 M). `tools/bench_compare.d` compares logs,
  taking each row's minimum over the repeats. Instructions are the measure:
  two runs of one binary agree to 0.1 %; the logged times are whole µs,
  too coarse for most rows.
- **Profiles.** A profiling driver (a git-ignored `src/zz_prof.d`) loops
  one page's frame, or one phase of it (build, layout with the cache
  dropped, paint), under `perf stat` and `perf record -e instructions:u`
  (self cost per symbol and per source line, then frame-pointer call graphs
  for inclusive cost), round 1 against the current tree, in `-b bench`
  builds with line tables.

### The gaps, before and after

LDC `-b bench`, instructions per iteration; `r1`: round 1; `r2`: round 2's
final tree; `r3`: this round's final tree (`ea3eaa329`: the fuzz fixes, the line-budget
protocol on, the cheaper `insetAt`). `r1` and `r3` re-measured in one sitting at the end
(`results/round3-end-r1-*`, `results/round3-end-*`); `r2` from the re-baseline
(`results/round3-base-cur-*`). Earlier r3 trees: `round3-final-*`, `round3-final2-*`.

| case                 | variant               | r1     | r2     | r2 vs r1 | r3     | r3 vs r1 |
| -------------------- | --------------------- | ------ | ------ | -------- | ------ | -------- |
| 1 toolbar-30         | A                     | 82.2 k | 92.5 k | +12.4 %  | 83.3 k | +1.4 %   |
| 10 diagram-200n-400e | A                     | 601 k  | 679 k  | +13.0 %  | 597 k  | −0.7 %   |
| 1000 lengths         | fixed                 | 25.5 k | 25.5 k | +0.0 %   | 25.5 k | +0.0 %   |
| 1000 lengths         | fluid                 | 46.6 k | 46.5 k | -0.0 %   | 46.5 k | −0.0 %   |
| 1000 lengths         | token                 | 79.4 k | 79.4 k | -0.0 %   | 79.4 k | +0.0 %   |
| 11 form-3x10         | A                     | 169 k  | 214 k  | +26.5 %  | 170 k  | +0.6 %   |
| 12 cards 1280        | plain auto-fit cards  | 202 k  | 257 k  | +27.4 %  | 232 k  | +14.9 %  |
| 12 cards 1280        | subgrid rows          | 740 k  | 1.09 M | +47.2 %  | 933 k  | +26.0 %  |
| 13 cards-100         | A anim                | 454 k  | 522 k  | +15.1 %  | 454 k  | +0.1 %   |
| 2 tooltips-200       | A                     | 671 k  | 797 k  | +18.8 %  | 678 k  | +1.0 %   |
| 24 fluid cards       | terminal 120 (layout) | 208 k  | 294 k  | +41.7 %  | 255 k  | +23.1 %  |
| 24 fluid cards       | gui 1280 (layout)     | 292 k  | 390 k  | +33.6 %  | 347 k  | +19.0 %  |
| 24 fluid cards       | gui 1280              | 376 k  | 481 k  | +28.0 %  | 432 k  | +14.9 %  |
| 3 showMore-100       | A                     | 625 k  | 712 k  | +13.8 %  | 626 k  | +0.1 %   |
| 4 panels-100         | A                     | 1.19 M | 1.39 M | +16.8 %  | 1.19 M | +0.0 %   |
| 5 autoScroll-100     | A                     | 196 k  | 238 k  | +21.5 %  | 185 k  | −5.8 %   |
| 6 virtual-1e5        | A                     | 163 k  | 189 k  | +16.4 %  | 166 k  | +1.8 %   |
| 9 sticky-20x50       | A                     | 1.47 M | 1.79 M | +21.8 %  | 1.44 M | −2.0 %   |
| dashboard 1280       | rows/columns (layout) | 116 k  | 140 k  | +20.6 %  | 121 k  | +4.6 %   |
| dashboard 1280       | rows/columns          | 206 k  | 237 k  | +15.2 %  | 212 k  | +2.9 %   |
| dashboard 1280       | grid (layout)         | 232 k  | 310 k  | +33.7 %  | 282 k  | +21.6 %  |
| dashboard 1280       | grid                  | 320 k  | 406 k  | +26.9 %  | 372 k  | +16.1 %  |
| dashboard 1280       | grid, no cache        | 343 k  | 430 k  | +25.4 %  | 403 k  | +17.5 %  |
| form 1280            | size group            | 147 k  | 182 k  | +24.1 %  | 151 k  | +3.0 %   |
| form 1280            | subgrid               | 471 k  | 706 k  | +49.9 %  | 587 k  | +24.5 %  |
| form 1280            | subgrid, no cache     | 616 k  | 888 k  | +44.3 %  | 921 k  | +49.7 %  |
| nested depth 2       | subgrids              | 181 k  | 281 k  | +54.8 %  | 226 k  | +24.9 %  |
| nested depth 2       | grids                 | 178 k  | 248 k  | +39.1 %  | 203 k  | +13.7 %  |
| nested depth 2       | subgrids, no cache    | 243 k  | 379 k  | +55.5 %  | 366 k  | +50.3 %  |
| nested depth 2       | grids, no cache       | 530 k  | 833 k  | +57.1 %  | 802 k  | +51.4 %  |
| nested depth 4       | grids                 | 319 k  | 445 k  | +39.5 %  | 360 k  | +12.9 %  |
| nested depth 4       | subgrids              | 339 k  | 548 k  | +61.6 %  | 433 k  | +27.8 %  |
| nested depth 4       | subgrids, no cache    | 512 k  | 826 k  | +61.5 %  | 800 k  | +56.3 %  |
| nested depth 4       | grids, no cache       | 2.03 M | 4.37 M | +115.3 % | 4.24 M | +108.9 % |
| nested depth 6       | subgrids              | 516 k  | 850 k  | +64.9 %  | 660 k  | +27.9 %  |
| nested depth 6       | grids                 | 499 k  | 697 k  | +39.6 %  | 560 k  | +12.1 %  |
| nested depth 6       | subgrids, no cache    | 872 k  | 1.43 M | +64.0 %  | 1.38 M | +58.3 %  |
| nested depth 6       | grids, no cache       | 5.51 M | 19.3 M | +250.1 % | 18.7 M | +239.7 % |

### Where round 2's extra instructions went

**The flow core (every page).** None of Q9's pages uses CSS box
properties, yet each paid for them, three ways:

1. _Record copies._ `const r = nodes[n]` copied the whole 296-byte
   `NodeRec` (256 B in round 1) in every query, paint and arrange helper,
   and `itemPtr`/`paramsPtr` did so per Grid item; `RawBuffer`'s append and
   `open`/`leaf`/`container` took the record by value (three copies per
   node built). Appending was 16 % of the panels page's instructions.
2. _Inlining lost._ `unwind`, `heightFor` and `flowChildW` grew past LDC's
   inlining budget with round 2's CSS cases: the column-of-boxes layout ran
   18 % more instructions with nothing new to do.
3. _A test per helper per child._ `marginH`/`marginV`/`clampSize`/`setCb`
   each test `css == none` on their own (twelve tests a child in
   `arrangeFlow`), `close` four, and `ctxKey` mixed a containing-block
   width every node has as −1.

The builder's `Lay` grew from 136 to 416 bytes (the CSS fields): a box's
literal is built and its CSS fields tested at build, about 100
instructions a box more than round 1 (`boxes`: 696 → 781 a box). That one
is not closed (below).

**Grid, per phase.** Self cost per function, round 1 → round 2, grouped by
phase (perf samples; shares of the extra instructions):

| phase                                                                   | dashboard (layout) | subgrid form (frame) | nested grids, depth 6 (frame) |
| ----------------------------------------------------------------------- | ------------------ | -------------------- | ----------------------------- |
| placement (`place`, `itemOf`'s record, `resolveLines`/`linesOf`)        | 35 %               | 44 %                 | 35 %                          |
| contributions (`collect*`, `contrib`, `itemW`/`itemH`)                  | 39 %               | 28 %                 | 26 %                          |
| §12.1 re-run and its dependency tests (`rows_`, `*RowDependent`)        | 11 %               | 2 %                  | 12 %                          |
| `solve`'s own setup (gaps, limits, a ~400-byte `Grid` copied per solve) | 9 %                | 1 %                  | 14 %                          |
| step 3.3's limit sums (`sizeAxis`'s classification)                     | 3 %                | −2 %                 | −3 %                          |
| the rest (core queries, scratch, copies)                                | 3 %                | 27 %                 | 16 %                          |

The query counts per frame are round 1's (minimum, maximum, height and
baseline queries match on every page), except the subgrid form's
min-content queries (23 → 43) and the no-cache case below: the growth is
per solve, not more solves. Placement dominated because it ran on every
solve, and a grid solves several times a frame (each measure, intrinsic
query and arrange; a subgrid's items again inside each ancestor's solve).

### The fixes

Each is a commit with its numbers (`results/round3-fix*-ldc.txt`).

1. **The flow core's per-node CSS tax** (`ae24192f4`). Records by
   reference (`ref const r = nodes[n]`; `arrangeNode` re-reads its record
   after a deferred build, the one thing that appends to the node table
   during layout, and recurses by index because `kids` may move); `NodeRec`
   by reference through `open`/`leaf`/`container` and `RawBuffer`'s append;
   `unwind`'s empty case, `heightFor`'s no-CSS case and `flowChildW` inline
   again; **open question 2, decided: a per-node bit**, `kidsCss` (a child
   has CSS), set at close, makes `arrangeFlow` and `flowChildW` templates
   whose no-CSS instance is round 1's loop; `close` tests a child once; the
   relative-offset pass joins the placed pass; `ctxKey` mixes the
   containing block only for a node with CSS. A hot/cold `NodeRec` split was
   not needed: taking the record by reference removed the copies the split
   would have shrunk. Q9 pages +12–27 % → +0.5–3.9 %.
2. **Placement once a frame** (`bef146760`). Placement is a function of
   the params and children (fixed for the frame), the explicit grid's size
   and auto-repeat, the subgridded axes, the inherited line names and the
   asking layout's orientation; it is memoised per frame under those
   (`LayoutCtx.memoOf`/`memoize`, a core-owned table dropped with the query
   cache and off with it, so the no-cache ablation still recomputes all).
   `Inst` holds the params by pointer; `LayoutCtx` reads its writing mode
   once; axis items are not initialised before being assigned. Subgrid
   form 680 → 556 k, nested grids depth 6 683 → 550 k.
3. **A subgrid's placement shared across askers** (`2e937d0a8`): keyed by
   the asker's orientation, not identity (39 → 18 misses a frame at depth
   6); params ownership copies short arrays with a loop. Nested subgrids
   depth 6 733 → 648 k.
4. `test(ui-q9-iter): log the spec overrides in shard order` (`4c5dd13ea`):
   the directory order differed between hosts, so `out/oracle-overrides.txt`
   reordered on pc2-local and hid real changes in the diff that checks each
   fix. (It caught one: the first memo key left out the asker's writing
   mode, and `subgrid-baseline-009`'s disputed override failed differently.)

### Owner's decisions on the round-3 report, 2026-12-05, and what was done

1. **Fix the fuzzer failures at their root, each with a regression test;
   fuzz a fresh range clean.** Done: both fuzzers run clean over seeds
   100000–119999 (20,000 seeds each; round 1's at five widths a seed, round
   2's at three). Seven failures, six causes, each its own commit with a
   test that failed before and passes after:
   - 100208 (round 1's, `c4f182ef6`): a subgrid container's padding read at
     the basis its last arrange committed (in "Invariants" below).
   - 109215 (round 1's, `e3c373dc7`): **the same class, another site, not
     the subgrid path** — a grid floors a spanning item's minimum
     contribution by its padding and read a container item's fluid padding
     without entering it (`LayoutCtx.insetAt`: the provisional basis for
     columns, its width for rows). The subgrid in the shrunk tree only
     triggers the second measure.
   - 108181 (round 2's, `ed0fa95eb`): a fit-width column's
     close-time height left a child's percentage margin at 0 and was trusted
     at every width above its fit (`fitStable` now off for such a parent).
   - 112304 (round 2's, `6bcc31ff3`): a vertical box's block size read its
     children's percentage padding as the last context left it (now resolved
     against the inline room and undone).
   - 117267, 117843 (round 2's, `b14ecc4f4`): a vertical line box sized a
     horizontal atom's width without its percentage padding (`pctPadW`): a
     text −1 wide.
   - 117105 (round 1's, `15fcf5032`): a size group read a member sized by its
     container (a fluid text size) at whatever basis the container last had;
     now at the container's provisional basis. Its test runs the seed's tree
     as generated (a hand-shrunk tree did not reproduce it).

   Four of the six are one class: **a length that depends on a context
   (container basis, containing block) read outside the context that
   resolves it**. Round 4's input: make such reads go through one accessor
   that takes the context, instead of fields that hold the last one.

2. **One more speed pass; the size-group form; re-measure.**
   - `93296fcc2`: `boxRec` tests `Lay`'s 24 CSS fields as one block of
     bytes first (contiguous, all zero by default; any nonzero byte falls
     through to the field tests, so no answer changes). 100 boxes build
     76.2 → 72.4 k (round 1 69.6 k), panels 1.211 → 1.195 M (round 1
     1.196 M). The same test on the length fields gained nothing. Shrinking
     `Lay` itself (a side record for the CSS fields) changes the authoring
     API (`Lay(margin: …)` throughout the harness): not done.
   - `6cb45728f`: below 480 px (48 cells) the size-group form stacks each
     label over its value (`review.viewer.groupForm.wordsStayWhole`, which
     failed before: "ada@example.org" 110 px wide for a 120 px word).
   - No further per-item Grid win was taken: the profile's remaining
     per-item costs are the features listed under "Gaps left open".
3. **The no-cache nested-grid growth: accepted** (2026-12-05), and
   confirmed by the resize sweep below: real frames, resized or not, pay the
   cached cost.
4. **Finish the line-budget protocol: done**, on by default (its section
   below): `#7`, `#9` pass, the in-scope skip ceiling is 0, cost within
   noise.
5. **`Lay` size (optional): not attempted, measured only.** The build's
   remaining +28 instructions a box is the caller materialising the 416-byte
   `Lay` literal (`in Lay` passes it by reference; the CSS block is zeroed
   and then tested as one block in `boxRec`). Every way to avoid it without
   changing the authoring surface keeps the fields inside `Lay` (named
   struct-literal arguments `Lay(margin: …)` need fields; a constructor with
   named parameters still builds the whole struct; out-of-line storage needs
   an allocation the `@nogc pure` builder cannot make), so it would move the
   cost, not remove it. Recommendation for round 4: `Lay(css: CssLay(…))`
   or a `box(css: …)` parameter, a one-time change to the harness's literals.

### Gaps left open, with their causes

Closed (final table): the lengths (±0 %); six Q9 pages at or below round 1
(auto-scroll −5.8 %, sticky −2.0 %, diagram −0.7 %, panels ±0.0 %, show-more
+0.1 %, cards +0.1 %). Within 2 % but above noise (two runs agree to 0.1 %):
form +0.6 %, tooltips +1.0 %, toolbar +1.4 %, virtual list +1.8 %. Within
5 %: the size-group form (+3.0 %) and the rows/columns dashboard (+2.9 %,
+4.6 % layout only); their remainder is the build's, first below. Not closed,
each the price of a round-2 feature (accepted by the owner on 2026-12-05 as
round 4's input):

- **Build, +28 instructions a box** (the `boxes` microcase: 696 → 724 a box
  after `93296fcc2`, 781 before it; texts are at round 1). `Lay` is 416
  bytes (136 in round 1): every box literal initialises the CSS fields
  (their 24 tests now cost one block compare). This is the toolbar's and the
  virtual list's remaining 1–2 %, and the rows/columns dashboard's. Round 4: a hot/cold split, or the CSS fields
  out of `Lay` (`Lay(css: …)`), which changes the authoring API.
- **Grid pages, +12–23 %** (dashboard +16 %, cards +15 %, fluid cards
  +15 % a frame, nested grids +12–14 %). 2–4 points of it are new in this
  round's final tree: the fuzz fix for seed 109215 reads a container item's
  fluid padding at the right basis on every solve (`e3c373dc7`, made cheaper
  in `ea3eaa329`, 256 → 232 k on the cards; round 3's earlier tree, which
  read it wrong, was 225 k). The rest: per item and per solve, round 2's features (margins, min
  sizes, aspect ratios, insets and gutters read per item in contributions;
  §12.1's row-dependency tests on every solve; baselines in both axes; the
  explicit grid's line names in placement misses) cost what the profile
  shows above; placement is no longer the largest share. Round 4: Grid in
  core (one record read per item instead of an accessor call per property).
- **Subgrids, +24–28 %** (form, nested subgrids, subgrid cards +26 %): the
  above, plus line-name inheritance (`nameBlock`, `withNames`, the names
  in the publication) and the publication copy (`fromHost`, round 2's
  fix for a dangling slice) on every measure and arrange. The subgrid
  form's page also does more since the viewer fix (its labels wrap in an
  `auto` track: 531 → 579 k); without that it is +13 %. Round 4: a narrow
  per-axis subgrid record.
- **No cache, nested, ×1.5–3.4**: open question 3 below; real frames,
  resized or not, do not pay it (the resize sweep below).

### Open questions 2–4, decided

2. **"Has CSS" bit or hot/cold split:** a per-parent bit (`kidsCss`) and
   records by reference (fix 1). The split is not needed for speed; it
   would still shrink the build (below) and is left to round 4.
3. **Limited contributions and the no-cache blow-up:** no reuse. With the
   cache on, every minimum is cached and the nested cases are linear in
   depth. Without it, §12.5.2's limited contribution is floored by the
   minimum contribution, which asks the item's min-content size (round 1
   skipped that floor: a bug), and every query is answered afresh, so each
   level asks its child twice: min-content queries at depth 4 and 6 went
   360 → 936 and 924 → 4,278 (round 1 → round 3), max-content 485 → 765 and
   1,400 → 3,537. Reusing a minimum across those queries is a cache, which is
   what the no-cache ablation turns off. The ablation's cost is the
   spec-correct floor's. **Accepted by the owner on 2026-12-05.**
4. **Integer or 1/64 px node geometry: 1/64.** `UIQ9_LAYOUT_SCALE=1` runs
   the corpora on whole-px geometry: it loses 22 fixtures (all 19 of
   `engine-utopia`, `grid_percent_items_nested_moderate`, `grid-gap-001`,
   `orthogonal-writing-mode-001#3`). Laying out and checking the 590
   taffy-grid fixtures costs 6.204 G instructions at 1/64 against 6.193 G at
   whole px (+0.17 %, `results/round3-geometry-scale-ldc.txt`): layout does
   the same integer arithmetic in finer units, and only the edges read are
   rounded. Recommendation: fractional (1/64) node geometry everywhere, the
   pages' lengths in layout units, edges rounded where geometry leaves
   layout (round 2's AUT40 wording).

### Nested grids under a resize: real frames pay the cached cost (2026-12-05)

The owner asked whether the accepted no-cache growth (open question 3)
reaches real frames. `ui.resize` (`src/resize_bench.d`, `0067f5c48`) lays
the nested pages out (gui, 900 high) at a width that changes every frame —
1 px steps over 360–1280 px, and 16 jumps across that range — with the
cache on, against a frame repeated at 1280, a cold first frame (a fresh
`Ui`) and the cache off, and prints each frame's queries and misses. Round 1
(`31770efa4` with the bench shim `259fa965c`) against this tree, LDC
`-b bench`, same sitting on pc2-local, two runs each, agreeing to 0.1 %
(`results/round3-resize-*`); instructions per frame:

| page              | steady 1280           | 1 px steps            | jumps                 | cold                  | no cache                 |
| ----------------- | --------------------- | --------------------- | --------------------- | --------------------- | ------------------------ |
| grids, depth 2    | 182 k → 206 k (+13 %) | 183 k → 206 k (+13 %) | 187 k → 211 k (+13 %) | 220 k → 248 k (+13 %) | 532 k → 805 k (+51 %)    |
| grids, depth 4    | 311 k → 350 k (+13 %) | 336 k → 382 k (+14 %) | 331 k → 372 k (+12 %) | 373 k → 420 k (+12 %) | 2.03 M → 4.23 M (+108 %) |
| grids, depth 6    | 453 k → 508 k (+12 %) | 515 k → 577 k (+12 %) | 489 k → 547 k (+12 %) | 526 k → 591 k (+12 %) | 5.47 M → 18.6 M (+240 %) |
| subgrids, depth 2 | 185 k → 230 k (+24 %) | 185 k → 230 k (+24 %) | 185 k → 230 k (+24 %) | 197 k → 246 k (+25 %) | 247 k → 369 k (+49 %)    |
| subgrids, depth 4 | 346 k → 439 k (+27 %) | 346 k → 439 k (+27 %) | 346 k → 439 k (+27 %) | 359 k → 458 k (+28 %) | 519 k → 804 k (+55 %)    |
| subgrids, depth 6 | 525 k → 667 k (+27 %) | 525 k → 667 k (+27 %) | 525 k → 667 k (+27 %) | 540 k → 687 k (+27 %) | 882 k → 1.39 M (+58 %)   |

Misses per frame (min-content queries / misses), depth-6 grids: round 1
76–91 / 21, this tree 102–117 / 21, cache on, every row; cache off 924 / 924
and 4,278 / 4,278. **Verdict: the acceptance stands.** A resized frame
misses exactly as often as a repeated one, because the query cache lives for
one frame (`Ui.reset` drops it, in round 1 as now): nothing a steady frame
keeps can be invalidated by a width change. Resize frames cost the cached
figures (+12–14 % grids, +24–28 % subgrids, the same gaps as "Gaps left
open"); the no-cache growth appears only with the cache switched off. No fix
needed; a cache kept across frames (round 4's choice, not built) would make
the key's width matter.

### The line-budget protocol (in-scope skips `#7`, `#9`): finished, on by default

`grid-align-baseline-line-clamp-001.tentative#7` and `#9` pass:
wpt-check-layout 3,406 → 3,408, its in-scope skip ceiling 2 → 0 (floor
raised to 3,408) (`e13049c8e`). The protocol (css-overflow-4 §4.1: a line
clamp's lines run on through nested blocks):

- **Heights.** `LayoutCtx.heightForBudget(e, w, budget, consumed)`: the
  budget is in the query's key, the answer records the lines it consumed
  (`QEntry.c`), and the layout of `e` reads its budget (`lineBudget`) and
  reports what it used (`linesUsed`). `Lines` clamps at the smaller of its
  own clamp and the budget.
- **Blocks.** `Block` has a `clamp` (the harness sets it from
  `-webkit-line-clamp` instead of skipping); its flow asks each child's
  height under the lines left (its own clamp, or the budget its own height
  was asked under) and its content ends after the child that used the last
  line; the children after it are laid out as they are (overflow).
- **Last baselines.** The kind-3 query carries the budget in its key and
  runs the layout under it (`lastBaselineBudget`: the clamp line's).
- **Arrange.** A block hands each child the budget its height was asked
  under (`LayoutCtx.handBudget`, a per-frame side table, empty unless a
  clamp ran); the core arranges that child under it, so a nested block ends
  at the clamp line when it lays itself out
  (`review.round2.lineBudget.nestedBlocks`: clamp → block → five lines, all
  three 30 high; without the hand-down the lines were 50).

**Cost.** A budget now belongs to the node it was asked for (`budgetNode`),
so a query under no budget does nothing new: one test of `budgetNow` per
height query; the budgeted path (key mix, save and restore) is out of line.
LDC `-b bench`, two runs each, interleaved, against the tree before
(`results/round3-lb-base-*` against `round3-lb-on-*`): every case −1.4 % …
+0.2 % (the logs' +0.8 % rows are 3-digit rounding of 1.18 M against
1.19 M; the base's own two runs differ as much). **Within noise on every
page, so it is on by default**; the compile-time switch, `UIQ9_LINE_BUDGETS`
and `-c unittest-linebudgets` are gone. (The prototype in `a21d7d940` cost
+0.0 … +5.5 %, median +1.6 %: it mixed the budget into every height's key and
saved and restored its state on every query.)

### The viewer's three flaws

Fixed, each with a test (`9eadc8feb`), the viewer resynced and its shots
retaken (`8904df5d7`):

- `forms-px-360` broke "Europe/London" inside the word: the subgrid form's
  value track went below the value's longest word. The labels wrap in an
  `auto` track and a value keeps its longest word (`minmax(min-content,
1fr)`) (`review.viewer.forms.wordsStayWhole`). The `Sizing.group` form
  below it broke "ada@example.org" at 360 px: a size group cannot let its
  labels shrink, a reason to prefer subgrid there. Below 480 px it now
  stacks each label over its value (`6cb45728f`). Cost: the page
  does more (labels wrap), subgrid form 531 → 581 k a frame.
- The dashboard's toolbar sat 8 px from a step-3 heading, top-aligned: a
  spacing step (`space(s, m)`) and centred
  (`review.viewer.dashboard.toolbarClearOfHeading`).
- At 360 px the "»" sat at the toolbar's right edge: `OverflowRow` puts it
  one gap after the last item shown (`review.viewer.dashboard.moreBesideItems`;
  `q9.A.1`'s oracle moves with it).

### Invariants

- Corpora at round 2's counts or better after every commit: taffy-grid 590,
  review 46, **wpt-check-layout 3,408 with 0 in-scope skips** (3,406 and 2
  until the line-budget protocol; floor raised, ceiling lowered),
  wpt-subgrid 335, ladybird-subgrid 33, fuzz 3, engine-utopia 19. `out/`
  unchanged by every fix; the line-budget commit changes it only by the two
  fixtures now passing. The font tier's bias is unchanged (−0.025 px
  horizontal, +0.029 px vertical).
- 163 tests pass on LDC and DMD (round 2's 152, the viewer's 3, seven fuzz
  regressions, the line-budget hand-down). Cache on equals cache off,
  measure equals arrange, edges abut, tracks plus gaps equal the content
  box, frame-owned params, `fragment`'s order: the invariant tests and both
  fuzzers pass on their default seeds and on 100000–119999.
- The fuzz regressions: `invariants.fuzz.seed100208.subgridContainerBasis`,
  `invariants.fuzz.seed109215`,
  `invariants.fuzz.seed117105.groupMemberInContainer`,
  `review.round2.fuzz.seed108181.percentMarginNotStable`,
  `review.round2.fuzz.seed112304`,
  `review.round2.fuzz.seed117267.orthogonalAtomPadding` (117843 is the same
  case). Each failed before its fix.

### Round 4's inputs observed here

- **Grid in core** would remove the placement memo's indirection and the
  per-item accessor calls (`LayoutCtx` reads a record per property:
  `widthOf`, `heightOf`, `marginOf`, `aspectOf`, … each a load of
  `nodes[e.n]`); contributions were 26–39 % of Grid's growth.
- **A narrow per-axis subgrid record**: subgrids pay for line names in
  placement (`linesOf`, `resolveLines`, `nameBlock`) and for the
  publication copy (`fromHost`) on every measure and arrange.
- **A hot/cold `NodeRec`** would shrink the build's 300-byte record and
  the 416-byte `Lay` literal (the build's remaining gap).
- **`RawBuffer`'s bounds assertions** are 13 % of a column layout's
  instructions (live in `-b bench`, as in round 1); kept.
- **Bounded layout-time materialisation**: untouched.

## Round 2: full CSS Grid Level 2 and subgrid compliance (part B)

Round 2's brief is `BRIEF-round2.md`. Part A (`proto/ui-q9-r2-oracle`)
built the three-engine oracle (`fixtures/oracle/`, schema
`sparkles.css-grid-oracle/1`: Chromium 156, Firefox 158, WebKitGTK 2.54
vote); this part made the engine pass it. Nothing was cut and nothing was
optimised beyond keeping round 1's costs in check; the costs added are
below.

```bash
cd docs/research/ui-authoring/experiments/ui-q9-iter
./run.sh 'dub test --compiler=ldc2 --skip-registry=all'   # 152 tests pass (plus any git-ignored src/zz_*.d debug hooks)
./run.sh 'dub test --compiler=dmd  --skip-registry=all'   # 152 tests pass
./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i fixtures'   # the corpora; logs in out/, table in out/oracle-summary.txt
```

### Owner's decisions, 2026-11-30 (6 and 7: approved 2026-12-05)

1. **Scope.** A fixture that needs another formatting context (inline
   formatting, floats, multi-column, tables, line-clamp, …) is outside Grid
   compliance for now. It counts as "out of scope: <mode>", by mode, not as
   a fail or a skip.
   - Part A's label decides (`outOfScope` on the record, worked out from
     the fixture tree; `scopeOf` in `css_fixtures.d`). Until the labels
     landed, a classifier by skip reason and round 2's inline failure
     clusters stood in.
   - A labelled fixture that passes counts as a pass.
   - The gate (`fixtures.oracle.all`) covers everything else. In-scope
     fails and skips stay under ceilings that only fall, to 0
     (`inScopeFailCeilings`, `inScopeSkipCeilings`). Passes stay over a
     floor that only rises (`oracleFloors`).
   - Skip reasons now name the property the harness does not lower.
   - **Where the labels differ from the owner's count:** part A's rule
     keeps an atomic inline-level box (`inline-block`, `inline-grid`)
     alone on its line in scope, as the atom form of Ahem text. So the
     73 inline-block baseline failures (`grid-align-baseline-flex-*`,
     `-grid-*`, `grid-container-baseline-001`,
     `flex-content-resolution-columns-002`,
     `grid-container-ignores-first-letter-001`) are in scope. So are 31
     skips: text directly in a grid (15: anonymous grid items, where the
     fixture tree loses the text's position among the elements), a
     `column-reverse` flexbox (12) and DejaVu text (4). The owner
     expected these to be out of scope. Either the rule changes or the
     engine needs line boxes of atoms with baselines.
2. **Subgrid edge padding follows the browsers (60 px).** The parked 90 px
   test is gone, and so is the `subgridEdgeHypothetical` switch, with the
   hypothetical-item code it guarded. Nothing else needed either.
   `review.codex.32.subgridUnoccupiedEdgeFollowsBrowsers` asserts the
   browsers' answer. `codex_subgrid_empty_edge_padding`'s override is
   `rejected`, so its Chromium/Firefox majority golden gates.
3. **Overrides.**
   - `fixtures.oracle.overrides` gates them: an `approved` override must
     pass, a `rejected` one is ignored (the vote stands), a `proposed` one
     is run and listed. The log is `out/oracle-overrides.txt`.
   - An approved override is the record's golden, compared by the
     record's `exact`. The three Taffy ones are off the pixel grid, so they
     compare within 1 px.
   - `taffy-grid` passes **590 of 590**; its floor is 590.
   - The fix for `grid_absolute_safe_static_outer_cb_tentative`: an
     abspos box with both insets auto in a static parent gets css-position-3
     §4.1's inset-modified containing block. It runs from the
     static-position rectangle's edge on the alignment's side to the far
     edge of the containing block. Centred, it is centred on the rectangle
     and reaches out to the nearer edge.
   - `safe` then aligns an overflowing box to that block's start (§5.2),
     and `safe` now reaches the core (`Lay`/`CssBox` `jSafe`, `aSafe`).
     Before, the box aligned in the rectangle itself and ignored `safe`,
     so boxes 2, 3 and 5 were off.
   - The focused test is `review.round2.abspos.safeStaticOuterCb`.
4. **Fractional-font tier: done** (step 4 below). `fixtures.engine.utopia`
   holds part A's 19 em-atom goldens to the tier gate and the bias check.
5. **Sticky is deferred** to the scrolling design (UI-Q9, authoring slice
   A3): `position: sticky` stays out of scope (part A's `sticky` label).
6. **Lone non-Ahem text runs stay in scope**, laid out with the
   prototype's advance tables (DejaVu Sans's per-glyph units, DejaVu Sans
   Mono's 0.6021 em). They move to text-layout's TL-M3 measurements once
   those exist (TLD-008). Text _in lines_ in such fonts stays out of scope
   (`dejavu-text`, `dejavu-metrics`, `monospace-text`).
   _Correction (round 3):_ this was part A's ruling (SCHEMA.md), recorded
   here as the owner's before the owner had decided it. The owner approved
   it on 2026-12-05.
7. **The tier's bias bound is relative** (part A, SCHEMA.md, `c30ce4d13`):
   per axis, `|m| ≤ min(max(0.1, W), W + 0.05)`, where `m` is our mean
   signed error from the median over the edges where the voters are not
   all integral, and `W` the largest of the voters' own mean deviations.
   No more biased than the most biased browser (or 0.1 px when every
   browser is within that), and never 0.05 px past it. The absolute
   ±0.1 px it replaces was stricter than Chromium (−0.285 px) and Firefox
   (+0.176 px) vertically. `fixtures.engine.utopia` enforces it.
   _Correction (round 3):_ part A proposed this bound (`c30ce4d13`); it was
   recorded here as the owner's decision before the owner had made it. The
   owner approved it on 2026-12-05.

### Closing round 2: the in-scope tail (current status)

| corpus             | pass      | fail | skip (in scope) | out of scope, by label                                                             | disputed |
| ------------------ | --------- | ---- | --------------- | ---------------------------------------------------------------------------------- | -------- |
| `taffy-grid`       | **590**   | 0    | 0               | 0                                                                                  | 0        |
| `review`           | **46**    | 0    | 0               | 0                                                                                  | 0        |
| `wpt-check-layout` | **3,406** | 0    | 2               | 37: table 20, pseudo-element 8, sticky 4, multicol 3, block-in-inline+inline-box 2 | 58       |
| `wpt-subgrid`      | **335**   | 0    | 0               | 1: text-indent 1                                                                   | 4        |
| `ladybird-subgrid` | **33**    | 0    | 0               | 0                                                                                  | 2        |
| `fuzz`             | **3**     | 0    | 0               | 0                                                                                  | 2        |
| `engine-utopia`    | **19**    | 0    | 0               | 0 (all 19 in the font tier, gated by it)                                           | 0        |

Bias (`out/engine-utopia.txt`): horizontal −0.025 px over 2,414 edges
(bound 0.062: Firefox +0.012 is the worst voter); vertical +0.029 px over
3,543 edges (bound 0.285: Chromium −0.285). From steps 2–4 (3,401 and 330
passing; 4 fails, 3 + 5 skips) every in-scope fail and all but two skips
are closed, and no fixture that passed before fails (`out/oracle-*.txt`
compared after each commit). The ceilings are now fails 0 everywhere and
skips 0 except `wpt-check-layout`'s 2; the floors rose to 3,406 and 335.

| closed                                                      | fixtures                                                   | cause and fix                                                                                                                                                                                                                                                                                                                                                                                                                                                            | focused test                                           |
| ----------------------------------------------------------- | ---------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------ |
| `calc(P% ± L)` track sizes                                  | `grid-percentage-auto-rows-indefinite-height-003#4` (skip) | engine: `TF.percent` carries the length (`fnPctPlus`): the percentage of the content box plus the length (css-values-4 §10.12); against an indefinite size the whole sum is `auto` while the grid is sized, then resolves against the size found (css-grid-2 §7.2.1)                                                                                                                                                                                                     | `review.round2.track.calcPercentPlusLength`            |
| lone monospace runs                                         | `subgrid/auto-track-sizing-001#1`…`#5` (5 skips)           | part A ruled them lone text runs (in scope, SCHEMA.md). Harness: a lone run in `monospace` with a set `line-height` uses DejaVu Sans Mono's advance; on a `"ua"` page `font-size` stays `medium` until set, and `medium` is 13 px in `monospace` (a Chromium probe on the oracle's shell: 13 px, 7.828 px a glyph; the harvest drops the test's `html { font: 16px/1 monospace }` as the default size, so the vote ran at 13 px). `#2` and `#3` then needed the next row | `review.round2.font.monospaceMedium`                   |
| a row subgrid's own columns                                 | `auto-track-sizing-001#2`, `#3`                            | engine: an item of a subgrid of our rows contributes at the widths the subgrid's own columns give it. Those were clipped to the subgrid's content box (right for inherited columns, whose edge tracks lose its insets; wrong for its own, which may overflow it: an `auto` column is at least its item's min-content). The text was measured at 58 px, six lines, and laid out at 70.45, five                                                                            | `review.round2.subgrid.ownColumnsOverflowContentBox`   |
| a central synthesised baseline in a vertical grid's columns | `grid-justify-baseline-003`, `-004` (2 fails)              | engine: `justify-self: baseline` in a vertical grid aligns along the vertical inline axis; an item in the grid's own vertical mode synthesises its baseline there (css-align-3 §9.1), and with `text-orientation: mixed` its dominant baseline is central: halfway, not at its edge (`colShims`)                                                                                                                                                                         | `review.round2.baseline.justifyCentralSynthesised`     |
| `-webkit-text-orientation`                                  | `grid-self-baseline-two-dimensional#11`, `#12` (2 fails)   | harness: it is `text-orientation`'s legacy alias (css-writing-modes-4 §5.1); ignored, `sideways` left vertical items' dominant baseline central instead of alphabetic, 3–12 px off per column                                                                                                                                                                                                                                                                            | `review.round2.baseline.webkitTextOrientationSideways` |
| malformed subgrid host data                                 | `subgrid-baseline-009` (disputed; its proposed override)   | engine: `LayoutCtx.fromHost` returned a slice into the publication store; a grid that publishes to its own participants appends to the store, which can move, and `Grid.arrange` then read its host's record through the dangling slice. `fromHost` copies the record into the call's scratch; `hostAxis`'s guard is an assertion now. The override still fails (by 20–90 px on 6 boxes: it is disputed, part A's proposal is Chromium's)                                | `review.round2.subgrid.hostDataSurvivesPublishing`     |
| a vertical core box's inline size (fuzzer)                  | none (seed 147, once `calc()` tracks joined the fuzzer)    | engine: `inlineSize`'s core loop read a fixed child's height as its last arrange set it; a content-box height grows by its resolved percentage padding, so measuring after the arrange gave 41 where the box was sized 40. It now resolves its children's percentage padding against zero for the query (cyclic), as `runIntrinsic` does                                                                                                                                 | `review.round2.vertical.pctPaddingIntrinsicInline`     |

**Still open in scope** (2 skips, not fixed by design):

- `grid-align-baseline-line-clamp-001.tentative#7`, `#9`: a line clamp
  whose lines are in a nested block (css-overflow-4 §4.1 counts the
  clamp container's descendant lines in order; the block holding the
  clamp line ends there, and so do its ancestors up to the container). The
  core cannot express it: `Lines.clamp` is a build-time parameter, and a
  box's height is a query cached per (node, width) with no budget in the
  key, so a block cannot hand its remaining line budget down. It needs a
  protocol addition: a line-budget input to the height query (in the cache
  key) and a "lines consumed" answer, or a clamp-aware measure. That is a
  layout-protocol decision for round 3/4, not a Grid gap.

**Cost:** LDC `-b bench` on pc2-local, `91b4e5c1c` (before the closing
commits) against `22ff000b8`, instructions per iteration over all 135
cases (`results/round2-close-bench-{before,after}-ldc.txt`): mean +0.06 %,
−2.2 % to +3.2 %. Two cases move by more than 1 %: rows/columns layout
(+3.2 %, no grid: the core's vertical `inlineSize` change is not on its
path, so code layout) and the trace without counters (+2.8 %; the same
trace with no cache moved −2.2 %: the noisy `trace` cases again).
Subgrid pages +0.6 % to +0.9 %: `fromHost` copies a subgrid's host
record into scratch at each of its measures and arranges. Grid pages
without subgrids and Q9 pages are within ±0.3 %.

**Fuzz:** `review.round2.fuzz.cssInvariants` draws `calc(P% ± L)` tracks now
(a third of its percentage tracks, the length −10…19); its 400 seeds at three
widths, cache on and off, and round 1's fuzzer, stay green.

### Round 2 status (after the owner's decisions, before steps 2–4; the current table is in "Closing round 2")

| corpus             | pass      | fail | skip (in scope) | out of scope, by mode                                                                                                   | disputed |
| ------------------ | --------- | ---- | --------------- | ----------------------------------------------------------------------------------------------------------------------- | -------- |
| `taffy-grid`       | **590**   | 0    | 0               | 0                                                                                                                       | 0        |
| `review`           | **46**    | 0    | 0               | 0                                                                                                                       | 0        |
| `wpt-check-layout` | **2,817** | 73   | 22              | 529: inline 348, float 134, table 20, float+inline 11, inline+line-clamp 9, inline+multicol 3, float+sticky 3, sticky 1 | 58       |
| `wpt-subgrid`      | **326**   | 0    | 9               | 1: inline 1                                                                                                             | 4        |
| `ladybird-subgrid` | **33**    | 0    | 0               | 0                                                                                                                       | 2        |
| `fuzz`             | **3**     | 0    | 0               | 0                                                                                                                       | 2        |
| `engine-grid`      | **17**    | 0    | 0               | 0                                                                                                                       | 1        |

The disputed fixtures are listed in each `out/oracle-<corpus>.txt`. Since
the sixth pass, `wpt-check-layout` went from 2,761 to 2,799 passing,
`wpt-subgrid` from 286 to 324 and `taffy-grid` from 587 to 590. No fixture
that passed before fails. In-scope skips closed:

- em and rem track sizes (`px64`): 40 fixtures;
- the root's `P%` and `calc(P% ± Lpx)` sizes, min/max sizes and paddings,
  resolved against a block viewport of fixed size (`rootPercentages`): 15;
- `scrollbar-gutter: stable`, and size containment at fixed sizes: 6;
- fractional percentage tracks (`TF.percent` in hundredths, `fnPctX100`);
- `gap: normal`;
- a `-start` line name;
- `justify-items`/`align-items: safe`, inherited by items;
- `position: fixed` under a transformed, positioned root.

### Atomic inline lines, line-clamp and the font tier (scope extension, steps 2–4)

The owner widened the scope to atomic inline lines, `<br>`, floated
roots, `column-reverse` and `line-clamp`, and asked for the
fractional-font tier gate. Part A relabelled scope to match
(`outOfScope`: DejaVu or monospace text, block-in-inline, inline boxes,
`text-indent`, multicol, tables, sticky, pseudo-elements); its last two
commits are merged (`068f40bab`, `d4decfe35`).

| corpus             | pass      | fail | skip (in scope) | out of scope, by label                                                             | disputed |
| ------------------ | --------- | ---- | --------------- | ---------------------------------------------------------------------------------- | -------- |
| `taffy-grid`       | **590**   | 0    | 0               | 0                                                                                  | 0        |
| `review`           | **46**    | 0    | 0               | 0                                                                                  | 0        |
| `wpt-check-layout` | **3,401** | 4    | 3               | 37: table 20, pseudo-element 8, sticky 4, multicol 3, block-in-inline+inline-box 2 | 58       |
| `wpt-subgrid`      | **330**   | 0    | 5               | 1: text-indent 1                                                                   | 4        |
| `ladybird-subgrid` | **33**    | 0    | 0               | 0                                                                                  | 2        |
| `fuzz`             | **3**     | 0    | 0               | 0                                                                                  | 2        |
| `engine-utopia`    | **19**    | 0    | 0               | 0 (all 19 in the font tier, gated by it)                                           | 0        |

`wpt-check-layout` went from 2,817 to 3,401 passing, `wpt-subgrid` from
326 to 330; no fixture that passed before fails (`out/oracle-*.txt`
before and after each step). All 73 former in-scope failures pass. The
in-scope fail ceiling of `wpt-check-layout` is 4, not 0: those were
out of scope (`inline`) until part A's relabelling, and 4 of its 15 fail now; the
skip ceilings fell to 3 and 5.

**What the core gained** (the design cost):

- `src/lines.d`, `Lines`: one custom layout, about 250 lines. Its
  params are pieces (a word of N glyphs, an atom child, a `<br>` child,
  each with a preceding collapsible space), the glyph and space
  advances, the strut's ascent and descent, a used `line-height` and a
  `clamp`. It measures, takes intrinsic sizes (max-content: the longest
  forced line; min-content: the widest piece), and arranges: greedy
  breaking, the strut with half-leading above (truncated to a layout
  unit as Blink does), atoms on the baseline (an `inline-block`'s last
  baseline, other atoms' first; none, or a scroll container: the
  margin box's line-under edge; under a central dominant baseline the
  centre), `vertical-align: <length>` shifts, `vertical-lr` lines
  mirrored within themselves, rtl from the right. `<br>`s get the
  strut's content area at the line's end. The line count is published
  with `setResult` (the tier's `lines`).
- `CustomLayout.blockContainer` (Block, Lines): a clipping block
  container's first and last baselines stay its content's in grid and
  flex alignment (a clamped box's last is its clamp line's); a flex or
  grid scroll container's are synthesised. CSS 2's margin-edge baseline
  of a clipping `inline-block` applies only in a line, where `Lines`
  applies it.
- `Measured.lastBaseline` from Block, Flex and Grid (it was the bottom
  edge): a block's last in-flow child's, a flex container's from its
  physically last line and item, a grid's from its last row (its
  baseline-sharing items first, `last baseline` ones included).
- Flex: `columnReverse`, `wrapReverse`, `last baseline` self-alignment
  in a line (flush to the line's end), a column's fixed height as its
  main size when measured (its lines wrap), and one rule for both
  container baselines (`containerBaselines`): the physically first
  (last) line, its shared baseline, else its physically first (last)
  item.
- `absoluteRect`: one inset set puts the box against it whatever its
  self-alignment (every engine does); a vertical box shrinks to fit in
  its inline axis (the height) and then takes its block size;
  `mirrorX` swaps physical left and right in `vertical-rl`; `baseline`
  (`last baseline`) self-alignment of an abspos box is `start` (`end`). Grid: an
  auto-repeat count fits a min size above the max size.
- `ctx.wantsLastBaseline` (`Ui.wantLast`): a layout computes
  `Measured.lastBaseline` only when a last baseline was asked for, and
  `lastBaselineFor` caches its answer like a height.
- Nothing else in the core changed: no new node fields. Text in a line
  is not a node, so the cache, the
  measure/arrange agreement and `fragment` see atoms as ordinary
  children.

**Harness** (`css_fixtures.d`): text runs keep their position among
the children (`FxElem.runs`); a block container whose in-flow
children are all inline-level (text, `<br>`, `inline-*` atoms) is a
`Lines` box; inline runs beside blocks go into anonymous blocks, text
in a grid or flex container into anonymous items (`FxD.anon`: laid
out, not compared); a floated root is shrink-to-fit and a
formatting-context root; `cqi` font sizes of a fixed-width size
container resolve statically (truncated to a layout unit); the strut
is Ahem (0.8/0.2 em) or DejaVu Sans (0.928/0.236 em), each rounded to
a pixel as Blink rounds a font's metrics, and a DejaVu space between
atoms is 651/2048 em. `justify-self: left`/`right` follow the
containing block's direction, not the item's. A non-atomic inline box,
text in another font in a line, and other `vertical-align` values are
skips; monospace text in an anonymous item too.

**Tier gate** (step 4): a record with `expected.tier` is held to it in
place of the edge rule: every unrounded edge, relative to the root's
unrounded top-left, within `lo`…`hi` (1e-6 slack), and every line
box's count equal to `expected.tier.lines`. `fixtures.engine.utopia`
runs part A's 19 em-atom goldens (`fixtures/oracle/engine-utopia/`) and
the bias check; the corpus is in the summary table too.

| axis       | edges | ours          | Chromium | Firefox | WebKit |
| ---------- | ----- | ------------- | -------- | ------- | ------ |
| horizontal | 2,414 | **−0.025 px** | −0.000   | +0.012  | −0.000 |
| vertical   | 3,543 | **+0.029 px** | −0.285   | +0.176  | +0.020 |

All 19 fixtures pass the per-edge range and line counts. The vertical
bias was +0.21 px with the line height rounded and +0.11 with it
floored; truncating the fluid font size to a layout unit (as Gecko
truncates to its app units) brought it to +0.03. Four fixtures are
voted as a pair (Firefox dissents): there the median is the midpoint of
Chromium, which floors the half-leading to a pixel, and WebKit, which
does not; the engine sits on WebKit's side (+0.48 px at the nav atoms
of `utopia_demo_510`), inside the range.

**Cost**: LDC `-b bench` on pc2-local, `d3bf249cc` (before step 2)
against `063e2153f`, instructions per iteration over all 135 cases
(`results/round2-inline-bench-{before,after}-ldc.txt`): mean +0.07 %,
−4.4 % to +1.4 % (the low end is the noisy `trace` cases; without them
the mean is +0.25 %). Grid pages +0.0 to +0.7 %, Q9 pages −0.0 to
+0.6 %. No bench page has a line box, so this is what the rest costs:
a `last baseline` query that no bench layout asks, Flex's and Block's
baseline bookkeeping, `CustomLayout.blockContainer` and the abspos
branches. The first run after step 4 showed nested grids at +70 %
(depth 2) to +210 % (depth 6): a grid's measure asked its last item's
last baseline, which re-measured that subtree uncached at every level.
Last baselines are now computed only when asked (`Ui.wantLast`,
`ctx.wantsLastBaseline`) and cached like heights (`063e2153f`).

**Fuzz**: the fuzzer builds `Lines` boxes (about one internal node in
twenty): random words, atoms (any random subtree), breaks, spaces,
`line-height` from `normal` to 0 and taller, shifts and clamps. 400
seeds at three widths, cache on and off, stay green.

**Focused tests**: `review.round2.lines.atomsWrapOnTheBaseline`,
`.brIsAForcedBreak`, `.lineClamp`; the corpora and the tier for the rest.

**What still failed or skipped in scope** after steps 2–4 (4 + 3 + 5; all
closed since but the two line-clamp skips, see "Closing round 2"):

- `grid-justify-baseline-003`/`-004` (2): a vertical item without a
  baseline in a vertical grid's inline axis, beside orthogonal items:
  5 px off.
- `grid-self-baseline-two-dimensional#11`/`#12` (2): 12–18 px in the
  inline axis.
- `grid-align-baseline-line-clamp-001.tentative#7`/`#9` (2 skips): the
  clamp count runs into nested blocks (`Lines.clamp` counts its own
  lines only; Block would need a line budget handed down).
- `grid-percentage-auto-rows-indefinite-height-003#4` (1 skip):
  `calc(50% + 10px)` as a length.
- `subgrid/auto-track-sizing-001#1`…`#5` (5 skips): monospace text
  (out of scope by the owner's rule, not yet labelled; request 4).

`subgrid-baseline-009` (disputed, override proposed) crashed on a
subgrid's host data whose track count was garbage; `hostAxis` now
treats malformed data as none. Where that data comes from is not
traced yet (round 3).

### The in-scope tail outside inline layout (scope extension, step 1)

The owner's scope extension closes every in-scope skip first that does not
need inline layout: 20 skips, 18 in `wpt-check-layout` (2,799 → 2,817) and
2 in `wpt-subgrid` (324 → 326). Every other fixture's result is unchanged
(`out/oracle-*.txt` before and after differ only in those lines). The 22
and 9 in-scope skips left are all the inline step's: text directly in a
grid (15), `column-reverse` (12) and DejaVu text in a named family (4).

| skips | what                                                                                                                                 | needed                                                                                                                                                                                                                                                            | focused test                               |
| ----- | ------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------ |
| 9     | `min-content`/`max-content` min/max sizes (`grid-item-min-width-margin-box-001`, `flex-sizing-*`, `standalone-axis-size-007`)        | engine: `minWKey` … `maxHKey`; `Ui.limitSize` resolves them (css-sizing-3 §3.2): inline axis the min-/max-content width, `fit-content` that clamped to the containing block's room; block axis the content height at the box's width, which `clampSize` now takes | `review.round2.limits.intrinsicKeywords`   |
| 5     | content-box percentage padding (`grid-items-percentage-paddings-margins-writing-modes-001`, `grid-item-min-width-margin-box-001#10`) | engine: `Lay.contentBox`; `applyCb` widens a fixed `w`/`h` by the resolved percentage padding, `limitSize` a fixed min/max, and a percentage min/max adds the padding and border (css-box-4 §5.1)                                                                 | `review.round2.contentBox.percentages`     |
| 2     | a vertical viewport (`grid-row-axis-self-baseline-synthesized-005`)                                                                  | harness: the viewport block lowers vertical, the root inherits it; the core already sizes the orthogonal flow by fit-content (css-writing-modes-4 §7.3)                                                                                                           | `review.round2.vertical.viewport`          |
| 2     | `calc(10% + 25px)` gaps (`grid-positioned-items-gaps-002#2`, `-rtl#2`)                                                               | engine: `colGapPct` beside a set `colGap` is their sum, clamped at 0 (css-values-4 §10.12), in a subgridded axis too; harness lowers both parts                                                                                                                   | `review.round2.gap.calcPercentPlusLength`  |
| 1     | `ch` (`subgrid-own-column-gap-does-not-inflate-intrinsic-width`)                                                                     | harness: the advance of "0" (css-values-4 §6.1.1): Ahem 1 em, `monospace` 0.6021 em, DejaVu 1303/2048 em                                                                                                                                                          | `review.round2.length.ch`                  |
| 1     | `float` on grid items (`grid-float-002`)                                                                                             | harness: `float` and `clear` do nothing on a grid or flex item (css-grid-2 §3.1, css-flexbox-1 §3); a block's floating child is still a skip                                                                                                                      | `review.round2.float.gridItemIgnoresFloat` |

- **Relabelled:** the list above had the last one as "a float inside a
  flex item". It is `grid-float-002`: floats _on grid items_, which the
  spec makes no-ops. So it needed no float layout and passes; nothing was
  relabelled out of scope.
- **What the keywords do not do yet,** each still a harness skip or an
  `auto`: a keyword min/max on a box in a vertical writing mode (skipped);
  a block-axis keyword where the box's width is not known when it is
  clamped (it acts as `auto`/`none`: a subgrid's own rows, a flex column's
  cross clamp); `stretch` as a min/max (skipped). A percentage basis
  (`pctBaseOf`, `knownHeight`) and a grid's own auto-repeat limits ignore
  keywords: they would ask the content they size (this was a recursion
  the fuzzer found). No corpus fixture needs any of these.
- **Content-box** percentage `width`/`height` beside padding remains a skip
  (no fixture has one).
- **Cost:** 0 to +0.7 % instructions per iteration over all 135 bench
  cases (mean +0.3 %; LDC `-b bench` on pc2-local, `427de4687` against
  this step's tip, `results/round2-tail-bench-{before,after}-ldc.txt`).
  Grid pages +0.1–0.3 %, nested grids +0.5–0.6 %, Q9 pages up to +0.7 %:
  the clamp now calls `limitSize` per limit instead of an inlined
  static helper, and every `CssBox` is 13 bytes larger (four keyword
  bytes, `contentBox`, `wBase`/`hBase`). A keyword limit itself costs an
  uncached `contentW` (or `heightBase`) per clamp of that box; no bench
  page has one.
- **Fuzzer:** a sixth of its boxes are `contentBox` and a tenth carry a
  keyword limit; 400 seeds at three widths, cache on and off, stay green.
  It found one bug on the way (a core column's arrange clamped a fixed
  child height without its keyword while the measure applied it: the
  arrange now passes the child's width).

### What remains

- **In scope:** only `grid-align-baseline-line-clamp-001.tentative#7` and
  `#9` (2 skips): a line clamp through nested blocks needs a line budget in
  the layout protocol ("Closing round 2" says why). Every other in-scope
  fail and skip is closed, and so is the malformed subgrid host data.
- **Out of scope** (by part A's labels): tables, pseudo-elements, sticky
  (deferred to the scrolling design, UI-Q9 / authoring slice A3),
  multicol, inline boxes and block-in-inline, `text-indent`; text in lines
  in DejaVu or monospace fonts.
- **Disputed:** 58 + 4 + 2 + 2 fixtures have no golden; the proposed
  `subgrid-baseline-009` override (Chromium's answer) still fails by
  20–90 px on six boxes.
- The tier gate, `<br>`, atoms, floated roots, `column-reverse` and
  `line-clamp` are done (steps 2–4); the tail outside inline layout too
  (step 1).

### Round 2 status (the sixth pass, before the owner's decisions)

Per voted corpus; the gate (every agreed and majority fixture passes, nothing
skipped) is met for every corpus whose fixtures the harness can express.
`wpt-check-layout`'s fails and its inline skips are the held inline
formatting cluster; its other skips are formatting contexts and properties
the harness does not lower (multicol, `float`, `display: table`, `position:
fixed`, `calc()` with percentages, `column-reverse`, `safe` keywords on
`center`/`end`, content-box percentage sizes with padding). Held means the
owner is deciding their scope; none of them fails for a Grid reason.

| corpus             | pass      | fail (all held inline) | skip: held inline | skip: other contexts / properties | disputed | floor |
| ------------------ | --------- | ---------------------- | ----------------- | --------------------------------- | -------- | ----- |
| `taffy-grid`       | **587**   | 0                      | 0                 | 0                                 | 3        | 587   |
| `review`           | **46**    | 0                      | 0                 | 0                                 | 0        | 46    |
| `wpt-check-layout` | **2,761** | 73                     | 357               | 250                               | 58       | 2,761 |
| `wpt-subgrid`      | **286**   | 0                      | 6                 | 44                                | 4        | 286   |
| `ladybird-subgrid` | **33**    | 0                      | 0                 | 0                                 | 2        | 33    |
| `fuzz`             | **3**     | 0                      | 0                 | 0                                 | 2        | 3     |
| `engine-grid`      | **17**    | 0                      | 0                 | 0                                 | 1        | all   |

`wpt-check-layout`'s 73 fails: `grid-align-baseline-flex-001`…`-004` (43),
`grid-container-baseline-001` (9), `grid-align-baseline-grid-001`…`-003`
(12), `flex-content-resolution-columns-002` (5), `grid-container-ignores-first-letter-001`
(3), `grid-align-baseline#1`: inline-block and inline-grid baselines, an
empty inline-block on a line, `::first-letter`. Its held inline skips are
text beside elements in a block or flex container (337), text directly in a
non-grid element, `<br>`, and `::first-line` text in a named non-Ahem family.
The disputed fixtures are listed in each `out/oracle-<corpus>.txt`.

### Counts

|                                                                  | round 1 (end)                         | round 2                                            |
| ---------------------------------------------------------------- | ------------------------------------- | -------------------------------------------------- |
| unit tests, LDC / DMD                                            | 120 / 120 passed                      | **134 / 134** passed                               |
| review corpus (46, Firefox goldens + `spec-overrides.jsonl`)     | 44 pass, 0 fail, 2 skip (listed gaps) | **46 pass**, 0 fail, 0 skip; `knownGaps` is empty  |
| Taffy corpus, round 1's Firefox goldens (592; now only reported) | 224 pass, 23 fail, 345 skip           | 549 pass, 42 fail (where Firefox dissents), 1 skip |
| Taffy corpus, three-engine oracle (590: 536 agreed, 51 majority) | — (430 at its first run, mid-round)   | **587 pass**, 0 fail, 0 skip, 3 disputed (listed)  |
| part B's corpus, three-engine oracle (15: 14 agreed, 1 majority) | —                                     | **15 pass**, 0 fail, 0 skip                        |

The oracle's pass floor (`taffyOracleFloor`, `review_fixtures.d`) is 587
and only rises; round 1's skip-based floor is gone; part B's corpus gates in
full (`fixtures.engine.oracle`). The logs are `out/taffy-oracle.txt`,
`out/engine-oracle.txt` and `out/review-fixtures.txt`.

**The gate is met** for every corpus voted so far: every agreed and majority
fixture passes, nothing is skipped. Only the three fixtures no two engines
agree on remain, waiting for the owner's decision on part A's proposed
overrides (`fixtures/oracle/spec-overrides.jsonl`, `review: proposed`):
`grid_absolute_safe_static_outer_cb_tentative`,
`grid_span_13_most_non_flex_with_minmax_indefinite{,_hidden}`. Part A's WPT
`checkLayout` and subgrid seed corpora had not landed when this was written;
they join the gate when they do.

### The continuation (after the coordinator's second brief)

- **Sub-pixel layout units** (`grid_percent_items_nested_moderate`).
  `Ui.layoutScale`: layout runs in units of 1/`layoutScale` of the unit
  components see (64: a browser's LayoutUnit). Every length handed to the
  core is in layout units, so fractions survive nested layout (a chain of
  percentage padding, margins and widths); `rectOf` rounds each _edge_,
  never a width, half up (the oracle study's §5.5), and `layoutRectOf`
  gives the raw units. The CSS harness runs at 64, which also makes
  fractional px lengths exact. AUT40's wording this implies: "components
  and painters see integer geometry: an element's rectangle is its layout
  edges rounded to whole units (half up); layout itself may run in finer,
  fixed-point layout units, and only its edges are rounded, at the boundary
  where geometry leaves layout." Cost: at scale 1 one test in `rectOf`; at
  64 the same integer work (the range shrinks 64×: ±524 288 px).
- **Percentage height chains** (`chrome_issue_325928327`): an item's width
  may follow a height through descendants (an aspect ratio under a chain of
  percentage heights). Such subtrees are marked (`heightDep`); intrinsic
  widths are answered under a known height (`pushKnownH`,
  `intrinsicWAtHeight`, undone with the query, uncached while pushed); a
  percentage height resolves against a parent's known or fixed height,
  except a grid's items (the grid pushes their area's). Grid's §12.1 re-run
  takes these items, its intrinsic size sizes rows against a fixed height,
  and a box arranged with a definite height lets its layout's queries see it.
- **Abspos hoisted through `position: static`** (the three
  `grid_absolute_*static*` fixtures): a static box is no containing block;
  its abspos descendants take the nearest positioned ancestor's padding box,
  or the grid area an ancestor grid names for them (the grid walks its static
  items, `ctx.hoist`); a static parent's content box is the static-position
  rectangle (§10.2), aligned by the box's own `justify-self`/`align-self`.
- **Vertical writing modes** (`grid_aspect_ratio_fill_child_max_height`,
  `grid_relayout_vertical_text`, and part B's corpus): `Env.vertical`,
  `Env.vrl`, inherited. A custom layout in a vertical mode runs logically
  (its context gives inline sizes for widths, block sizes for heights, CSS
  records transposed) and the core transposes what it places and measures
  (mirrored for `vertical-rl`). An orthogonal flow has a block size for an
  inline room (`blockSizeAt`) and min/max inline sizes (`inlineSize`); Grid
  takes its column contribution in its rows' definite room (§12.1 step 1).
  The core's own row and column boxes switch axes since the fourth pass
  (below). The fuzzer's unbounded vertical containers were closed in the fifth
  pass (an orthogonal item's width in an indefinite room is fit-content);
  vertical core boxes hold mixed children in the fuzzer again.
- **Subgrid line names inherited from the host** (§9): the host→subgrid
  publication is widened by, per subgridded axis, each spanned line's names
  as hashes (template, auto-repeat, areas' `-start`/`-end`, and what the
  host's own host handed it); the subgrid's `Lines` look them up beside its
  own. **The subgrid inset during the host's column sizing**: a subgrid's
  percentage padding is 0 while the host sizes its columns and resolves
  against its area afterwards (the browsers agree:
  `subgrid_percent_padding_*`). A Q2 container-relative (fluid) padding on a
  subgrid still resolves at its provisional basis during that sizing: CSS has
  no such length, and resolving it at the final width is cyclic.
- **Part B's corpus** (`fixtures/engine/test_fixtures/engine-grid/*.html`,
  voted by part A's harness on pc2-local into
  `fixtures/engine-oracle/engine-grid/`): 8 writing-mode and 7 subgrid
  fixtures; WebKit dissents on one.

Cost of the continuation, LDC `-b bench` against the first round-2 run:
+5 % on average (−0.5 % … +13 %), from the new per-node tests on the common
path (`heightDep`, the vertical flag in `heightFor`/`intrinsicW`, the
known-height push in `arrangeNode`) and, on subgrid pages, the name blocks
(+8–10 %). Against round 1: Q9 pages +11–25 %, Q2 grid pages +22–42 %,
lengths ±0 %. Round 3 has the profile to do.

### The utopia.fyi demo

The demo at the top of https://utopia.fyi/ (its `<div class="demo">`), at the
owner's request, as a page (`src/utopia_page.d`) and as an oracle fixture.

- **The values** (from its `.demo-root` rules; linear in `--fluid-screen`,
  unclamped, `--fluid-min-width: 210`, `--fluid-max-width: 686`, 1rem = 16 px):
  `--step--1` 9.75 → 12.5, `--step-0` 12.5 → 15, `--step-1` 15 → 20,
  `--step-5` 31 → 48; space s 12.5 → 15 (2xs ×0.5, xs ×0.75, m ×1.5, l ×2),
  pairs xs-s 9.375 → 15, s-m 12.5 → 22.5, m-l 18.75 → 30, s-l 12.5 → 30;
  radii 25 → 0; `.demo-wrap` `max-width: 686px` with side and bottom borders
  s-l, each later child a top border m-l; the header a space-between flex row
  (top m-l, bottom s-l, `--step--1`), the logo `--space-l`, links `flex-end`
  with `li+li` left borders xs-s; `h1` `--step-5` at line-height 1.05, the `p`
  `--step-1`; the steps a `repeat(auto-fit, minmax(150px, 1fr))` grid with gap
  s-l, each a border s with its `::before` counter a block bordered 2xs at
  the bottom; show space tints margin borders rgba(228, 154, 44) and padding
  borders rgba(169, 67, 154). Our text, same lengths roughly, same counts; a
  plain circle for the logo.
- **What the engine needed**: an unclamped fluid length (`LenKind.linear`:
  Utopia's steps extrapolate past 686 px, to the slider's 767); fluid heights
  and per-side fluid paddings (`Lay.padTop`/`Bottom`/`Left`/`Right`, `h.len`);
  `Slot.spaceMargin`/`spacePadding`. The basis is the containment boundary (the
  demo root is a query container), so nothing is per-width.
- **The oracle**: `fixtures/engine/test_fixtures/engine-utopia/` at 19 widths
  (210, 360, 500, 686, 767 and a sweep), the same values written as
  `calc(Apx + B * (100cqi - 210px) / 476)` on a query container, Ahem text,
  recorded locally one engine at a time (pc2-local was down). The vote
  disputes 16 and majorities 3: Chromium and Firefox agree within a pixel but
  not on every rounded edge of these fractional layouts, and WebKit snaps
  Ahem's advances at fractional sizes to whole pixels (its text wraps
  differently). So the test (`fixtures.engine.utopia`) holds the engine to
  Chromium's and Firefox's votes each, within a pixel per edge: 38 of 38
  pass. That needed the harness to read the `calc()` form, fluid font sizes
  and line-heights for Ahem, and border widths snapped down to whole pixels
  as browsers draw them (`Len.a = 1`), on top of the sub-pixel layout units.
  The `::after` overlays are not in the fixture (pseudo-elements are not
  measured and do not move anything); the `::before` counters and the step
  text are `div`s (the anonymous block the text forms); `.demo-wrap`'s bottom
  margin and the demo's letter-spacing are left out (no box moves with the
  first; the second makes Ahem's advances engine-specific).

### Part A's full corpora (status when this was written; the gate is not met)

| corpus (voted)     | agreed + majority | pass      | fail | skip | disputed | floor |
| ------------------ | ----------------- | --------- | ---- | ---- | -------- | ----- |
| `taffy-grid`       | 587               | **587**   | 0    | 0    | 3        | 587   |
| `review`           | 46                | **46**    | 0    | 0    | 0        | 46    |
| `wpt-check-layout` | 3,441             | **2,756** | 78   | 607  | 58       | 2,756 |
| `wpt-subgrid`      | 336               | **285**   | 1    | 50   | 4        | 285   |
| `ladybird-subgrid` | 33                | **31**    | 2    | 0    | 2        | 31    |
| `fuzz`             | 3                 | **3**     | 0    | 0    | 2        | 3     |

`codex_subgrid_empty_edge_padding` follows the Chromium/Firefox majority now
(the owner rejected the round-1 spec override on 2026-11-30; the switch and
the parked test are gone). The 14 proposed overrides,
reported by `fixtures.oracle.overrides` (`out/oracle-overrides.txt`): the
engine meets 3 (`agy_many_fr_total`, both `grid_span_13_*`), misses 3
(`codex_subgrid_empty_edge_padding`, which follows the majority;
`grid_absolute_safe_static_outer_cb_tentative`;
`grid-self-baseline-not-applied-if-sizing-cyclic-dependency-002#1`), and skips 8
(multicol baselines, a `<br>`).

The coordinator's order after the merge: subgrid (cluster 3), baselines (2),
vertical writing modes (4), the smaller ones (6); inline layout (1) and the
other formatting contexts (5) held, counted and listed. What each cluster's
pass gave, and what remains:

- **Subgrid** (189 + 19 fails, now 14 + 5). Closed: a subgrid's
  `repeat(auto-fill, [names])` fitted to its span with the names after it
  (`subgridLines`); orthogonal and reversed subgrids (vertical in horizontal,
  vertical-rl or rtl against the host), placed in their own axes and mapped
  into the host's (`SubMap`, `placeSub`, `mapItems`, `publishMapped`);
  inherited names in intrinsic sizing (nested participants carry their name
  blocks; a rows-only subgrid gets its row count and names, sizes unknown,
  right after placement); a subgrid's own areas clamped to its span; each
  placement line clamped to the span on its own (§8.4); `subgrid` on a
  non-grid-item, an abspos box or an independent formatting context (layout, paint,
  content or strict containment, size containers) behaving as `none`; an
  item-less subgrid holding its own border and padding; orthogonal items in a
  subgrid's known rows (`ownRowSizes`); a subgrid's margins in its edge layer,
  in rtl from the right. Open: `orthogonal-writing-mode-001#3`/`-002#3` (a
  three-level vertical-lr rtl chain whose border lands on empty edge tracks),
  `subgrid-no-items-on-edges-001` (an edge track wholly inside the inset needs
  a start past its end), `standalone-axis-size-011`, `abs-pos-002#2`,
  `grid-gap-003`/`-008`/`-009`, `scrollbar-gutter-001` (2),
  `subgrid-item-aspect-ratio-001` (2) and Ladybird's three aspect-ratio
  transfers, `item-percentage-height-001`, `subgrid-scroller-auto-height-padding`,
  `subgrid-auto-placement-of-row-spanning-items`,
  `subgrid-row-contribution-uses-resolved-fr-column-width`.
- **Baselines** (138 fails; the third pass below leaves the inline-held ones and 9 others). 70 need an inline-block's baseline
  (inline layout, held with cluster 1); 64 need row-axis baselines
  (`justify-self: baseline`) and baselines synthesized across writing modes,
  which the engine does not do (`grid-self-baseline-not-applied-if-sizing-cyclic-dependency-*`,
  `grid-*-axis-self-baseline-synthesized-*`, `grid-align-baseline-vertical*`,
  `grid-self-baseline-two-dimensional`); 4 others
  (`grid-baseline-004`, `grid-align-baseline-nested-intrinsic-sizing-001`).
- **Vertical writing modes** (≈120 fails, now 3 after the third pass below). Closed: `self-start` /
  `self-end` in the item's own writing mode per axis; vertical-rl's block start
  is the physical right in the logical view (margins, borders, padding,
  insets); an orthogonal block child as wide as its block size; percentage
  padding in an item's fit-content width (horizontal and vertical). Open:
  `grid-intrinsic-size-with-orthogonal-items` (6),
  `grid-spanning-items-orthogonal-flows-001` (2),
  `grid-item-sizing-`/`-positioning-orthogonal-flows-001` (4), and the core's
  own `Dir` row/column boxes (they switch axes since the fourth pass).
- **Smaller** (all closed but three): negative-line placement (an abspos root
  shrinks to fit), abspos with a grid container parent (margins collapse
  through a block that is no formatting-context root; the parent does not
  move down yet), auto-repeat counts fitting a definite max or min size,
  relative offsets' percentages of the grid area, `fuzz-1001` (an fr track
  crossed by an item keeps its min-content minimum under a max-content
  constraint, the Chromium/WebKit majority against the spec's step 3.3).
  Open: `grid-auto-repeat-max-size-002` (3: percentage max sizes),
  `grid-percentage-max-size-flex-rows-001` (3), and a tail of ≈30 one- and
  two-fixture cases (`grid-content-alignment-second-pass-001`,
  `flex-content-resolution-columns-002`, `grid-container-ignores-first-letter`
  and `-line`, which are inline).
- **Held**: inline formatting (≈350 skips: text beside elements, `<br>`,
  `display: table`) and layout properties the harness rejects (≈170 skips:
  multicol, `float`, `-webkit-line-clamp`, `contain: size`, `position: fixed`,
  `calc()` with percentages).

#### The third pass: baselines, orthogonal sizing, percentage limits

Counts before → after: `wpt-check-layout` 2,655 / 179 / 607 / 58 →
**2,737 / 97 / 607 / 58** (pass / fail / skip / disputed); `ladybird-subgrid`
28 / 5 → **31 / 2**; `wpt-subgrid` unchanged at 272 / 14 / 50 / 4; Taffy 587,
review 46, fuzz 3 unchanged. No fixture that passed before fails; the floors
rose to match. 132 tests pass on LDC and DMD.

- **Default font** (+3 Ladybird): a `base: "ua"` page's text is 16 px (the
  UA's `medium`), not Taffy's 10 px.
- **Row-axis baselines** (`justify-self: baseline`, `grid.d` `colShims`):
  sharing groups per column (first baselines by start column, last by end
  column), the shims in column sizing (`AxisItem.shim`) and in arrange
  (`Placed.jshim`). An orthogonal item's baseline is its own, along its
  block axis in the inline room its rows give (`Ui.blockBaselineAt`,
  `LayoutCtx.blockBaselineOf`); a vertical-rl item's block flow runs against
  ltr columns, so it joins the opposite group (`place`). A horizontal item
  synthesises its x baseline at its left edge (line-under, as a vertical
  mode has it). In a vertical grid the axis is the physical height: a
  horizontal item's baseline is its own, from its top, and a parallel one
  synthesises at its bottom. An rtl grid still falls back to start/end.
- **Column-axis baselines across writing modes** (`LayoutCtx.crossBaseline`):
  an item with no baseline in the layout's block axis synthesises it at the
  line-under edge, the block end in horizontal-tb and vertical-rl, the block
  start in vertical-lr; a vertical item in a vertical grid has its own. Ahem
  text in vertical-lr has its ascent toward the block end (`AhemText`). A
  synthesised baseline of a percentage height resolves against fixed rows.
- **The cyclic rule, refined** (`cyclicArea`): an item does not take part
  when its baseline is synthesised (no content of its own in a parallel
  mode: `LayoutCtx.ownBaselineOf`), its size in the axis is a percentage
  (size, min or max), and a spanned track is intrinsic (auto,
  min-/max-content, fit-content) or a flexible row. Fixed tracks and flexible
  columns break the cycle (the engines agree, `-cyclic-dependency-001/2/3`).
  Such an item aligns by the fallback of the set it asked for. "Orthogonal
  items whose block size follows their track" are covered by the same rule:
  their baseline in the column axis is synthesised from the inline size.
- **Orthogonal items sized in their rows**: an orthogonal item's width in
  arrange is its block size in its area's inline size (it used the
  max-content width); rows without a definite max give the grid's definite
  height instead of §12.1 step 1's infinite room; an auto-width orthogonal
  item spanning a row that is not fixed re-runs the columns once the rows are
  sized (`orthoRowDependent`, reusing the §12.1 re-run), which is what all
  three engines do; a fixed-height grid with orthogonal children sizes its
  rows in that height in `measure` too. (`grid-intrinsic-size-with-orthogonal-items`,
  `grid-item-sizing-`/`-positioning-orthogonal-flows-001`, three of
  `grid-spanning-items-orthogonal-flows-001`.)
- **Percentage limits** (the 6 percentage max sizes): a percentage
  min/max-height resolves against the parent's known or fixed height in the
  core's clamp (`clampSlow`); an auto-repeat count fits a percentage max/min
  of a definite containing block (`LayoutCtx.pctBaseOf`).

Cost: no profile taken. Grids without baseline-aligned or orthogonal items
pay one flag scan per column solve (`colShims`) and nothing else; a grid with
orthogonal items whose rows are not fixed now solves its columns and rows
twice (the re-run), and a fixed-height grid's `measure` scans its children
once for orthogonal ones.

**Still open, with the cause:**

- _Held (inline formatting)_: `grid-align-baseline-flex-001…004` (46) and
  `grid-align-baseline-grid-001…003` (14) measure `inline-block` spans'
  baselines; `grid-container-baseline-001` (9) is an `inline-grid` on a line
  between inline-blocks; `grid-container-ignores-first-letter-001`/`-line-001`
  (4) and `grid-align-baseline#1` are inline too.
- `grid-spanning-items-orthogonal-flows-001#1/3/4`: a spanning orthogonal
  item's rows come out a few px off; the distribution of its inline size over
  spanned auto rows with a vertical sibling needs a look.
- `grid-column-axis-self-baseline-synthesized-003#3`: in a vertical-rl grid a
  horizontal item's x baseline is 20 + 40 (padding plus Ahem's ascent) from
  its right in all three engines, not the synthesised edge: the rule behind it
  is not found yet.
- `grid-baseline-004` (3), `grid-self-baseline-two-dimensional#4/#7`,
  `grid-align-baseline-vertical-mixed`, `grid-align-baseline-nested-intrinsic-sizing-001`:
  not investigated.
- The single-fixture tail (≈20: `flex-content-resolution-columns-002` (5),
  `grid-placement-unknown-named-grid-line-001` (3),
  `grid-item-children-percentage-resolution-001` (2), and one each of
  `grid-intrinsic-width-minmax-tracks-001`, `grid-size-shrink-to-fit-001`,
  `grid-content-distribution-must-account-for-track-sizing-002`,
  `fixed-width-intrinsic-width-should-exclude-scrollbar-001`,
  `grid-item-min-contribution-fit-content-001`) and the subgrid list above
  (14 WPT, 2 Ladybird left: the aspect-ratio transfers closed with the font
  fix) are not started in this pass (the fourth pass below took them up).

A successor can run one fixture with `FXC=<corpus> FX='<name or prefix*>'
FXDUMP=1 dub test … -- -i zz.debug -e zz.debug2` (`src/zz_debug.d`, git-ignored, kept in
this worktree).

**Holding a track that starts after it ends** (`subgrid-no-items-on-edges-001`; the fourth pass closed the fixture another way, so this is kept only as the cost of the record change).
A subgrid clips its edge tracks to its content box (`hostLines`). When an edge
track lies wholly inside the inset, Chromium keeps the track's start where the
host put it (a zero-wide item there sits at the host's line:
`subgrid_percent_padding_inset`) but ends an area that reaches that edge at
the content edge, before the start. The pos/size record cannot say both. Doing
so means either a signed size (every reader of `colSize`/`rowSize` must clamp:
stretch, alignment, publication, the abspos areas, about 30 sites in
`grid.d`) or a third array of clipped ends that area computations read instead
of `pos + size` (one more `int` per track per axis, and the same sites switched
to it). Neither changes the cost of sizing; the risk is in the readers. Only a clamp
of the start was tried: it fixed this fixture and broke
`subgrid_percent_padding_inset` and `grid-gap-012`, so the record stays as
it is for now.

The harness now models `monospace` text with DejaVu Sans Mono's 0.6021 em
advance (the WPT subgrid tests use it) instead of Ahem's square.

#### The fourth pass: subgrid edges and gaps, baselines, the tail

Counts before → after (pass / fail / skip / disputed): `wpt-subgrid`
272 / 14 / 50 / 4 → **285 / 1 / 50 / 4**; `wpt-check-layout` 2,737 / 97 → **2,756 / 78**; the others are unchanged so
far. No fixture that passed before fails; the floors rose to match.

- **A subgrid's edge layers** (`edgeLayers`, `grid.d`): when none of a
  subgrid's items sits at one of its edges, that edge's layer (its margin,
  border and padding, plus the layers outside it) still sizes the edge track
  alone, as an empty item there would. An empty subgrid does the same at both
  edges (both layers on one item when it spans one track); it used to put
  the whole inset on one item spanning all its tracks. The spec's
  hypothetical items, which span from the nearest occupied track, stay off
  (`subgridEdgeHypothetical`, the `codex_subgrid_empty_edge_padding`
  majority). This closed `grid-gap-003`, `orthogonal-writing-mode-001#3` and
  `-002#3`, and `subgrid-no-items-on-edges-001`: its edge tracks now get the
  insets (50, 0, 0, 0, 50 instead of 20 × 5), so no track lies wholly inside
  the inset and the "track that starts after it ends" below never arises
  there. The record change it described is not needed for any fixture now.
- **Percentage gaps in a subgridded axis** (`solve`): resolve against the
  subgrid's content box there (the host's lines less its inset) once the
  host has sized them, and count as 0 while the host sizes them, as the
  engines do (`grid-gap-003`, `-008`, `-009`).
- **Implicit auto rows a subgrid never makes** (`ownRowSizes`): a subgrid
  whose rows are all fixed has known rows while the host sizes its columns
  even when its `grid-auto-rows` is `auto`, unless its items create implicit
  rows (`standalone-axis-size-011`: an orthogonal item two subgrids down).
- **Aspect ratios in a subgrid**: rows the host knows before it sizes its
  columns (all fixed) are handed to its subgrids' items, so an item whose
  width follows a percentage or stretched height through its ratio
  contributes that width (`subgrid-item-aspect-ratio-001#2`); and an item
  whose `justify-self` is `normal` is sized as a block with a ratio, its
  width transferred from its height even past its column, which a subgrid's
  column (no §12.1 re-run reaches it) can leave narrower (`#3`; `Placed.jNormal`).
- **Scrollbar gutters in the harness**: a `content-box` size includes the
  gutter (css-overflow-3: the bar is taken from the content box), and a
  vertical bar sits on the left in vertical-rl too, as in rtl
  (`scrollbar-gutter-001#1`/`#2`,
  `fixed-width-intrinsic-width-should-exclude-scrollbar-001`).
- **A subgrid's gap difference is a margin that cannot go negative**
  (`AxisItem.gapS`/`gapE`, `contrib`): half the difference between a
  subgrid's gap and its host's shrinks an item's box and margins down to 0,
  never below; the subgrid's edge layers are added outside that
  (`item-percentage-height-001`: an empty item beside a narrower gap keeps
  the subgrid's padding in its row). Baseline shims see both, as before.
- **An abspos box's area in a subgrid ends at the content edge** when it
  names the subgrid's last line, even where the last track starts past that
  edge (`placeAbsolute`; `abs-pos-002#2`, the same edge case as
  `subgrid-no-items-on-edges-001`, met without changing the track record).
- **Unstyled borders on a UA page** (harness): a border side whose style is
  not set is `none` there, so its width computes to 0 (Taffy's base
  stylesheet sets `solid`). This was the whole of `grid-baseline-004` (3).
- **`line-height: normal` in DejaVu** (harness): on a UA page, or under a
  family that is neither Ahem nor monospace, `normal` is the font's ascent
  and descent rounded each (0.928 and 0.236 em: 19 px at 16 px), as the
  engines lay it out (`grid-align-baseline-nested-intrinsic-sizing-001`).
  The text's advances stay Ahem-like.
- **The central baseline** (`Env.central`): in a vertical writing mode
  whose `text-orientation` is `mixed` or `upright` (the default), the
  dominant baseline is central, so a baseline synthesised from a parallel
  item's box sits halfway across it (css-align-3 §9.1); `sideways` keeps
  the line-under edge. This closed `grid-align-baseline-vertical-mixed`,
  and 5 of the held `grid-align-baseline-flex-002`/`-004` cases whose
  inline-blocks have no text of their own.
- **An abspos box's height is definite** when it is not `auto` or both block
  insets are set (`LayoutCtx.absDefiniteHOf`), so a percentage height inside
  resolves (`grid-item-children-percentage-resolution-001#13`/`#14`).
- **Implicit lines assumed to be named only on the search's side**
  (`Lines.nth`, §8.3.1): searching toward the start, the implicit lines
  after the explicit grid do not count as named, and the reverse
  (`grid-placement-unknown-named-grid-line-001` (3)).
- **`width: fit-content` is a content-sized preference** for an item's
  minimum contribution, like `min-content` and `max-content` (Chromium and
  WebKit; `grid-item-min-contribution-fit-content-001`, a majority).
- **A `position: fixed` root shrinks to fit** like an absolute one (harness;
  `grid-size-shrink-to-fit-001#3`).
- **`align-content` distribution in an orthogonal item's room**
  (`distributedGaps`): when every row is fixed and the height definite, the
  space `space-between`/`-around`/`-evenly` adds between the rows an item
  spans is known before the columns are sized, and its block size is laid
  out in that room (`grid-content-distribution-must-account-for-track-sizing-002`).
- **The core's row and column boxes switch axes in a vertical writing mode**
  (`Ui.append`, `NodeRec.revMain`): a box's `Dir` is logical there, so a
  column (the block flow) runs left to right in vertical-lr and right to
  left in vertical-rl, and a row runs down the inline axis. Sizes and
  alignments stay physical, as `Lay` gives them. No corpus fixture fails on
  it alone; `review.round2.vertical.coreFlowAxes` tests it, and the fuzzer
  now draws vertical core boxes (a quarter of them, holding leaves).

Cost of the fourth pass: no profile taken. The common path gains one test at
build (a vertical box), a per-row-placement flag in `arrangeFlow`, and, in
column sizing, a fixed-rows scan per grid (`fixedRows`, allocated only when
every row is fixed) and a `distributedGaps` call per orthogonal item. 133
tests pass on LDC and DMD.

**Still open after the fourth pass, with the cause:**

- `grid-spanning-items-orthogonal-flows-001#1/#3/#4`: not resolved. The
  engines size a spanning orthogonal item's rows and the horizontal item's
  column through more than one §12.1 pass (`#4`'s spanning vertical item
  ends up 110 px wide in a 100 px column); our single re-run lands a few px
  off. Needs Chromium's iteration order traced.
- `grid-intrinsic-width-minmax-tracks-001#23`: a max-content grid with an
  item spanning two auto columns and another in the second gives 15 + 95
  instead of 0 + 80: the spanning item's distribution under a max-content
  constraint adds space the non-spanning item already covers. Not traced.
- `flex-content-resolution-columns-002` (5): an empty `inline-block` on a
  line sits on the baseline (y = 8 in a 10 px Ahem line): inline layout,
  held.
- `subgrid-scroller-auto-height-padding`, Ladybird's
  `subgrid-rows-ignore-aspect-ratio-transfers-to-columns#2/#3`: above.
- The held inline-formatting clusters (`grid-align-baseline-flex-*` and
  `-grid-*` with text, `grid-container-baseline-001`, `first-letter`/
  `first-line`, `grid-align-baseline#1`) are unchanged.

Still open in the subgrid corpora: `subgrid-scroller-auto-height-padding`
(the harness's text model: its proportional "wrapping" is 128 px in our
Ahem-like metrics, about 75 in DejaVu Sans: proportional advances are not
modelled), and Ladybird's
`subgrid-rows-ignore-aspect-ratio-transfers-to-columns#2`/`#3`: a subgrid of
rows ignores its own `height` (the row extent is its height), so its ratio
should transfer from that extent to its width in arrange, and its column
contribution should ignore the ratio. The core's intrinsic width transfers
through the fixed `height` before the grid can say the axis is subgridded;
fixing it needs the core to drop a participant's size in a subgridded axis
(a per-layout hook beside `participates`), not done yet.

Cost: one scan of a subgrid's items per subgridded axis while the host
collects its axis items, and at most two extra axis items per subgrid.

#### The fifth pass: the engine-side Grid tail

Counts before → after (pass / fail): `wpt-check-layout` 2,756 / 78 →
**2,761 / 73**; `wpt-subgrid` 285 / 1 → **286 / 0**; `ladybird-subgrid`
31 / 2 → **33 / 0**; `engine-grid` 15 → **17** of 18 (three hand fixtures
added, one disputed). No fixture that passed before fails; the
floors rose to match.

- **An orthogonal item's first column pass, traced in Blink**
  (`grid_layout_algorithm.cc`, `ComputeGridGeometry` and
  `ContributionSizeForGridItem`): Blink sizes the columns, then the rows,
  and, when a block-size-dependent item's row room changed
  (`MayChangeBlockSizeDependentGridItemContributions`), the columns and the
  rows once more from their initial sizes, the rows keeping the previous
  pass's sizes as the items' room. In the first column pass an orthogonal
  item whose rows are not all definite measures with an indefinite inline
  room, and then lays out at a _fixed_ inline size equal to its max-content
  inline size (`BlockContributionSize`'s fallback). Our first pass used the
  grid's definite height as that room; it now uses the max-content inline
  size, which is also §12.1 step 1's "all other rows infinite". The re-run
  was already Blink's order (§12.1 steps 3 and 4). This closed
  `grid-spanning-items-orthogonal-flows-001#1`, `#3` and `#4` (Chromium and
  WebKit; Firefox dissents). No departure from §12.1 remains here: the spec
  re-runs the columns when a min-content contribution changed, Blink when
  the row room did, and the two differ only where a re-run would change
  nothing.
- **Step 3.3 under a max-content constraint** (`steps`, `sizeAxis`): the
  spec raises tracks with an `auto` minimum to the items' _limited
  max-content_ contributions there; Blink (`IsContributionAppliedToSet`,
  `kForMaxContentMinimums`, a standing TODO) raises only `max-content`
  minimums, with full max-content contributions, and so do Firefox and
  WebKit on the corpus. The step's auto-minimum branch is gone: an item
  spanning an empty `auto` column and one its neighbour already sizes to
  80 px gives the empty one nothing (`grid-intrinsic-width-minmax-tracks-001#23`,
  0 + 80 instead of 15 + 95). A departure from the spec's wording that all
  three engines make.
- **A subgrid ignores its own size in the axes it subgrids, before any
  aspect-ratio transfer** (the core hook `CustomLayout.hostSized`, beside
  `participates`: a layout names the logical axes the host it joined sizes;
  `Grid.hostSized` gives a subgrid's subgridded ones; `Ui.hostSizedH` maps
  them to the physical height when the host is its parent). The core's
  intrinsic width then transfers nothing from a rows-subgrid's declared
  `height`; the grid treats such a participant as row-dependent (its height
  is its area's, `subRowsOnly`, `itemH`), so the §12.1 re-run hands the
  columns the width its row extent gives through the ratio
  (Ladybird's `subgrid-rows-ignore-aspect-ratio-transfers-to-columns#2`/`#3`,
  Chromium and WebKit: 100 × 100 from a 100 px row, not 200 from
  `height: 200px`). `ladybird-subgrid` 31 / 2 → **33 / 0**.
- **The fuzzer's unbounded vertical containers** (`LayoutCtx.blockSizeOf`,
  `blockBaselineOf`, `fitInline`): in a vertical layout a horizontal item's
  block size for an inline room was its height at the room taken as its
  width. With the room indefinite (int.max: a vertical grid's rows without a
  definite max) and an aspect ratio, that became an unbounded height. Its
  width there is now fit-content in the room (css-writing-modes-4 §7.3: its
  max-content width when the room is indefinite). Shrunk (`shrinkSeed`, a
  greedy shrinker in `review_round2.d`, seed 57): a vertical box over a
  vertical grid (`minmax(auto, 2.29fr)` column) holding an empty horizontal
  item with `aspect-ratio: 1 / 3`, now
  `review.round2.vertical.orthogonalRatioBounded`. The fuzzer gives
  vertical core boxes mixed children again (they held leaves only), and
  passes its 400 seeds at three widths. Checked against the oracle with three
  hand fixtures in part B's corpus, recorded on pc2-local
  (`wm_orthogonal_ratio_item_*`): the shrunk case and one with text are
  agreed by all three engines and pass (0 × 0; 20 × 60); a third, two
  items with ratios and an auto item in `1fr 2fr` columns, is disputed
  (Chromium 280 × 360, Firefox and WebKit 50 × 180 with different rows) and
  listed. Vertical _grid, flex and block_ containers stayed out of the
  fuzzer here: let in, seed 358 found a 1-unit measure/arrange split two
  vertical grids deep (percentage tracks, a percentage-padded horizontal
  grid), traced and fixed in the sixth pass.
- **Proportional text in the harness** (`dejaVuSans`, `AhemText.units`): a
  `"ua"` page's text without a font family is laid out with DejaVu Sans's
  advances, measured in the three engines (2048 px, `font-kerning: none`;
  Chromium and WebKitGTK give the font units exactly, Firefox the same
  scaled from its 2000 px cap), a word the sum of its glyphs. The engines
  differ in that default face: WebKitGTK uses DejaVu Sans, Firefox DejaVu
  Serif, Chromium a Times-metric serif (`wrapping` at 16 px: 74.5, 77.0 and
  60.4 px); every engine's `sans-serif` is DejaVu Sans. This closed
  `subgrid-scroller-auto-height-padding` (Firefox and WebKit: one
  `wrapping` per line in a 100 px column; the Ahem-like 128 px word had
  widened the column) and, in passing, `grid-container-ignores-first-line-001#2`.
  Text in a named non-Ahem family still skips.

Cost of the fifth pass: none measured. The common path is unchanged but for
the hook's test in `intrinsicW` (a subgrid joined to its parent) and, for a
horizontal item in a vertical grid, two intrinsic-width queries per
block-size query (cached). Step 3.3's removal saves a distribution per span
group under a max-content constraint.

**Still open after the sixth pass:** no Grid fixture fails for an engine
reason. Left: the held inline formatting cluster (73 fails, 363 skips), the
harness's other unlowered contexts and properties (294 skips), the disputed
fixtures (70 across the corpora, waiting for the owner's overrides). The fuzzer
draws every container in every writing mode (the sixth pass, below).

#### The sixth pass: vertical containers in the fuzzer

The fuzzer now draws vertical grid, flex and block containers (a tenth of
its nodes set a writing mode, a third of those vertical). Seed 358 then
split measure from arrange by one unit two vertical grids deep, and seed 373
did the same through a vertical column flexbox. Shrunk with `shrinkSeed`,
which now also drops tracks, line names, flows, words and single
percentage-padding sides.

- **The cause: a vertical item's inline contribution read its percentage
  padding at the containing block as it was last set.** In a vertical
  layout, `minContentOf`/`maxContentOf` (`logicalInline`) add a vertical
  item's inline-axis percentage padding at the node's `cbW`. `cbW` holds
  whatever the last arrange set, and the arrange sets the item's area. So
  a first measure saw −1 (padding 0), the arrange sized and placed the
  item, and a later measure of the same parent saw the area and counted the
  padding. A horizontal item never showed this, because `intrinsicW`
  forces the basis to −1 for its own query.
  - Seed 358, shrunk: a vertical `auto` grid holding a vertical grid with
    `padding-bottom: 4%` (its inline end) and two text items: 26 measured,
    25 arranged.
  - Seed 373, shrunk: a vertical grid over a vertical column flexbox
    holding one with `padding-bottom: 5%` around a fixed inline size of 39:
    40 measured, 39 arranged.
- **The fix: an intrinsic size resolves its children's percentage padding
  against zero, whatever was set before.** This is CSS Sizing's cyclic
  percentage rule, which the horizontal path already followed.
  - Grid's column collection (`collectColsInto`) sets each item's basis to
    −1, as it already did for a subgrid.
  - The core's `runIntrinsic` sets every child's basis to −1 before a
    custom layout's `intrinsic` hook, so Flex, Block and Grid are all
    covered. The query undoes it, and a layout that knows a basis while it
    measures (Grid's rows) sets it again.
  - The arrange still resolves the padding against the area. The grid
    item stretches to its column with the padding inside, and the flexbox
    item overflows by it, aligned to the end. Browsers lay out percentage
    padding in a shrink-to-fit box this way, and the horizontal path's
    voted fixtures already pass with it, so no browser recording was
    needed.
- **Regression tests:** `review.round2.vertical.pctPaddingColumnSizing`
  (seed 358) and `review.round2.vertical.pctPaddingIntrinsic` (seed 373).
  Without the fix each fails with its 1-unit split, and with it each passes
  at 40, 160 and 700.
- **The fuzzer:** its 400 seeds pass at 40, 160 and 700 (1,200 layouts,
  each with cache on and off and a repeat). As a one-off check, 3,000 seeds
  at the same three widths also passed. LDC and DMD both pass 136 tests
  (134 tests and the 2 debug hooks), with 1 skipped (the parked
  `codex_subgrid_empty_edge_padding` test). Every corpus log in `out/` is
  byte-identical to the fifth pass's, so no fixture changed and no floor
  moved.

Cost: in each custom layout's intrinsic query, one test per child (`setCb`
checks for a CSS record; only a child with percentage padding goes further),
plus one more per grid item in column sizing. Not measured.

### Gaps closed, with the fixtures that show it

Every row of round 1's open-gap table, and the 23 Taffy failures:

- **Margins and min-/max-sizes in the core's `Lay`** (125 Taffy fixtures
  skipped on them). `Lay` gains `margin` (any side `auto` or a percentage),
  `minW`/`maxW`/`minH`/`maxH`, `aspect`, `inset`, `absolute`, size keywords
  (`wKey`/`hKey`: `min-content`, `max-content`, `fit-content`, `stretch`),
  percentage padding and the border/gutter shares of the padding, kept out of
  line (`NodeRec.css`, an index into `cssTab`). `heightFor` and the intrinsic
  widths clamp by them; the core's flow boxes lay out their children's
  margins. Grid: contributions carry margins and clamp; a specified minimum
  replaces §6.6's automatic one; a `min-content`/`max-content` size is a
  definite preferred size; auto margins absorb free space before
  self-alignment. (`grid_margins_*`, `grid_min_*`, `grid_max_*`,
  `grid_minmax_auto_fixed_item_*`, …)
- **Grid items' own contents.** 122 fixtures' items have element children:
  `flexbox.d` adds CSS Flexbox (§9: lines, flexible lengths with min/max
  violations, stretch, auto margins, `justify-content`/`align-content`,
  gaps) and block flow (fill-available widths, sibling margin collapsing),
  as custom layouts. They exist for the corpora; they are not general.
- **§12.1's re-run, aspect ratios.** An item whose width follows its row's
  height (an aspect ratio with a percentage or stretched height) gets its
  column contribution once the rows are known; the columns are re-resolved,
  then the rows (once). (`grid_rerun_*`, `grid_aspect_ratio_*`.) Aspect
  ratios transfer definite min/max sizes; in the block axis `normal` is
  `start` for such an item; an abspos box stretched in both axes keeps its
  width.
- **Named lines, `span name`, implicit area names.** A typed placement
  record per item (`ui.itemData(GridItem(…))`, owned like params:
  `LayoutData`'s four ints wrapped spans at 256) carries `n`, `name`,
  `n name`, `span n`, `span name`; templates, auto-repeats and subgrids'
  own lists carry line names; areas give `x-start`/`x-end`.
  (`grid_*named*`, `dev_named_lines`, `grid_overlarge_*`.)
- **Baselines over several rows; last baselines.** A synthesised baseline
  is the border box's bottom (a fixed-height grid too); a scroll
  container's is synthesised; an item with a block-axis auto margin takes
  no part; `last baseline` aligns the items ending in a row at its end
  (`Measured.lastBaseline`, `lastBaselineFor`). (`grid_align_items_baseline_*`,
  `dev_last_baseline`, `review.round2.lastBaseline.multiline`.)
- **Self-alignment `safe`/`unsafe`, `self-start`/`self-end`; multi-track
  `grid-auto-*`** (they cycle from the first after the explicit grid, from
  the last before it). (`grid_auto_columns`, `grid_auto_rows`, `*safe*`.)
- **Absolutely positioned grid items** (§10.1): the grid area is the
  containing block, `auto` or out-of-range lines the padding edge, a
  collapsed auto-fit track's lines the next live track's start or the
  previous one's end; CSS 2 §10.3.7/§10.6.4 with css-position-3's
  alignment in it (`absoluteRect`). A flow box's abspos children use its
  padding box. (`grid_absolute_*`.)
- **Percentage padding and gaps.** A parent's layout sets a child's
  containing-block width (`ctx.cbOf`) before querying or arranging it; a
  query undoes it, an intrinsic contribution resolves it against zero, the
  query cache keys on it. Gaps resolve against the content box (0 while
  indefinite). (`grid_percent_items_*`, `grid_*_gap_percent_*`.)
- **`overflow: scroll` gutters**: 15 px per scrollbar (Chromium's and
  WebKit's width for the base stylesheet; Firefox uses 12 and dissents),
  between border and padding, on the left in rtl; a box smaller than its
  gutters squeezes them. `overflow: auto` reserves none (no corpus fixture
  overflows an `auto` axis). (`grid_overflow_scrollbars_*`, `grid_scrollbar_rtl`.)
- **`direction` inherited through the environment** (`Env.rtl`): grids,
  flex rows and blocks mirror under it. Vertical writing modes remain open.

(Round 1's table's remaining rows, subgrid line names and the subgrid inset, and
vertical writing modes, are closed in the continuation above.)

- **Container min/max sizes**: an auto-height grid sizes its rows
  indefinitely, then redoes the fr (§12.7.1) and stretches auto rows
  (§12.8) in the height its min/max gave it; percentage rows resolve
  against that height. A stretched grid item or a flex item has a definite
  height (`Child.definiteH`). (`grid_min_height_*`,
  `grid_percent_tracks_indefinite_*`, `grid_fr_content_proportion_*`.)
- **The 23 round-1 Taffy failures, by root cause**: sub-1 fr sums under an
  indefinite height (the block axis is no min/max-content constraint:
  minimum contributions), baselines over several rows (the synthesised
  baseline), negative free space under `space-*` (their fallback is safe
  centre), percentage rows of an indefinite grid, overlarge lines and
  repeats (an auto-repeat repeats at least once and the explicit grid is
  cut at 10 000 lines; spans resolve end-clamped), the `fit-content` scroll
  container, and spanning minmax items (below).
- **Also**: relative offsets (`position: relative` insets), `display: none`,
  the `grid` shorthand's template form.

Where the engines depart from the letter of the spec and all three agree,
the engine follows them (`grid_span_2_min_content_fit_content_*`): §12.5's
step 3.1 takes spanning items' minimum contributions (not limited
min-content ones); step 3.3 limits their max-content contributions by the
spanned tracks' growth limits (a `fit-content()` one by its argument); a
`fit-content()` growth limit goes past its limit only up to its argument.

### Disputes and overrides

- Round 1's rule "under a max-content constraint `fit-content()` is
  `max-content`" and §12.5.2's "limited max-content contribution for auto
  minimums under a max-content constraint" were Firefox's: Chromium and
  WebKit keep the spec (limited _min_-content; the `fit-content()` limit),
  and the majority golden wins. The review corpus is still Firefox-only, so
  its `agy_auto_min_under_max_content` gets a spec override
  (`fixtures/spec-overrides.jsonl`): css-grid-2 §12.5.2, 50 px, as Taffy's
  majority `grid_minmax_auto_min_content`.
- `codex_subgrid_empty_edge_padding`: round 1's override (the spec's
  hypothetical item for an empty edge track, 90 px) was rejected by the owner
  (2026-11-30); the engine follows the browsers (60 px).
- Firefox dissents in 35 of the Taffy majorities (mostly the two rules
  above, the 12 px scrollbar, and abspos static positions), WebKit in 16
  (the §12.1 re-run of `grid_rerun_column_*`, auto-fit edge cases). The
  engine follows each majority.
- The 3 disputed fixtures are listed above, unrun.
- **Majority against literal spec:** `fuzz-1001` (Chromium and WebKit; Firefox
  dissents). An item crossing a `0.25fr` track, under a max-content
  constraint: §12.5 step 4 repeats step 3, whose 3.3 grows an auto-minimum
  track to the item's limited max-content contribution (20 px); the majority
  keeps the min-content one (10 px). The engine follows the majority (no step
  3.3 for items crossing flexible tracks, `grid.d`); the owner may want it
  listed among the overrides.
- **Cyclic baselines:** an item whose size in the alignment axis is a
  percentage (size, min or max) uses its fallback alignment instead of
  baseline alignment (css-align-3 §9.3); orthogonal items whose block size
  follows the track remain open.

### Invariants

Round 1's invariants hold and cover the new features:
`fixtures.taffy.invariants` lays out every runnable oracle fixture with the
query cache on and off and twice (same edges, deterministic, every flow
box's measure equals its arrange); `review.round2.fuzz.cssInvariants`
fuzzes 400 trees of the new properties and layouts at three widths. The
fuzzer found three bugs, fixed: boxes with percentage padding, an aspect
ratio, min/max sizes or a keyword reused their close-time height
(`fitStable`); and a flow box resolved a child's percentage `max-height`
against its own indefinite height. Edges abut and tracks plus gaps equal
the content box (the round-1 grid tests), frame-owned params (`ui.itemData`
is owned like params), and `fragment`'s order are unchanged.

### The viewer

`../proto-viewer/` hosts `ui-q9-iter` (`-c q9-iter`, `proto-viewer-iter`;
`adapters/q9iter/sync.d` derives its hooked core; `q9-grid` is the frozen
baseline and still builds). Its two layout bugs are fixed here, each with a
test that failed before (`review_viewer.d`): the dashboard stacks below
640 px (`dashGridFor`), the form's value track is `minmax(0, 1fr)`.
Screenshots: `../proto-viewer/out/iter/`; the hand-made golden matches (4/4).

### Cost

LDC `-b bench`, instructions per iteration against round 1
(`results/round1-bench-ldc.txt` → `results/round2-bench-ldc.txt`; this host
is shared with part A, so times are noisy and instructions are the measure):

| case                                                  | round 1 → round 2 |
| ----------------------------------------------------- | ----------------- |
| Q9 pages, option A (toolbar … form), per frame        | +7 % … +20 %      |
| Q9 pages, option B                                    | +7 % … +17 %      |
| Q2 grid pages (dashboard, cards, subgrid rows), frame | +16 % … +20 %     |
| Q2 grid, layout only                                  | +18 % … +25 %     |
| rows/columns (no grid), layout only / frame           | +15 % / +9 %      |
| subgrid form, size group                              | +17 % … +30 %     |
| nested grids/subgrids, depth 11–23, cached            | +24 % … +30 %     |
| nested grids, depth 11–23, **no cache**               | +41 % … +217 %    |
| length resolution (fixed, fluid, token)               | ±0 %              |

Where it goes (by construction; a profile is round 3's): `Lay` grew by the
CSS fields (passed by reference now; the first version copied it: +11–34 %
on Q9 pages); `NodeRec` by 9 bytes (`css`, `cbW`, `definiteH`); every
flow child pays a `css == none` test per helper (margins, clamps,
containing block) and the query key one more mix; Grid pays per item a
placement record lookup (`itemOf`), line resolution through `Lines`, the
§12.1 row-dependency test, and per spanning group the step-3.3 limit sum.
The no-cache nested-grid growth is extra _queries_: a limited contribution
is now floored by the minimum, which asks min-content (round 1 skipped it
for limited max-content: a bug), and the no-cache path answers every query
afresh.

### Requests to part A

1. Vote the review corpus (`fixtures/review/`, 46 fixtures, still
   Firefox 150 only) into `fixtures/oracle/review/`, so its two spec
   overrides (`agy_auto_min_under_max_content`,
   `codex_subgrid_empty_edge_padding`) are checked against Chromium and
   WebKit, and its Firefox-only goldens stop deciding anything.
2. The fixture tree omits script-applied styles: the two
   `grid_overlarge_auto_repeat_*` fixtures (now excluded) set their template
   from a `<script>`. Either record the post-script inline style or keep
   them excluded.
3. _Answered:_ label `css-grid/subgrid/auto-track-sizing-001#1`…`#5` out
   of scope. Part A ruled them lone text runs, in scope (SCHEMA.md); they
   pass.
4. _Answered:_ the bias rule's absolute ±0.1 px. It is relative to the
   voters' worst bias now, and names the pair case (decision 7: part A's
   proposal, which the owner approved on 2026-12-05).
5. (New, minor) `auto-track-sizing-001`'s fixture tree omits the test's
   `html { font: 16px/1 monospace }` size (as the default 16 px), so the
   vote page lays it out at `medium` monospace, 13 px, not the test's
   16 px. The goldens are consistent (all three engines voted at 13 px)
   and the engine matches them; recording `font-size` whenever the family
   is monospace would make the fixture the test.

### Open questions for round 3 (performance)

1. Where does the +16–30 % on grid pages go? A profile per Grid phase
   (placement, the record lookup, `Lines`, contributions, the re-run).
2. Should the core keep a per-node "has CSS" bit in the hot record (or split
   `NodeRec` hot/cold) instead of an index tested per helper?
3. Is the no-cache nested-grid blow-up (×3 at depth 23) acceptable as the
   ablation's cost, or should limited contributions reuse a cached minimum?
4. Integer node geometry costs one corpus fixture (sub-pixel percentages):
   fractional node rects (1/64) everywhere, or rounding at the edges as
   Grid does?
5. Round 4 inputs observed here: Grid in core would remove `itemOf`'s
   record lookup and the participation walk; a narrow per-axis subgrid
   record would have to carry line names (subgrid line-name inheritance is
   still open: the publication is ints); bounded materialisation is
   untouched by this round.

## Round 1: correctness, then sound measurement

Round 1 took both adversarial reviews (`../ui-q9-reviews/codex/REVIEW.md`,
32 findings; `../ui-q9-reviews/agy/REVIEW.md`, 18 findings and 25 probes),
turned every test they wrote into an oracle of the _correct_ behaviour,
fixed what they found at the root, rebuilt the benchmarks, and
re-evaluated the layout protocol. It also adopted the owner's later
direction: the target is a fully compliant CSS Grid Level 2 with subgrid,
so the eleven "deliberate deviations" below are now gaps (closed, or listed
as open with what closing them needs).

The sections after this one are the Q2 notes as they stood before round 1.
Where they disagree with this section, this section holds: the test
counts, the two-slot cache, the "cache on/off identical" claim, the
per-frame cost tables, the shaping-cache table and the deviation list are
all superseded here.

```bash
cd docs/research/ui-authoring/experiments/ui-q9-iter
./run.sh 'dub test --compiler=ldc2 --skip-registry=all'   # 120 passed
./run.sh 'dub test --compiler=dmd  --skip-registry=all'   # 120 passed
./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i "round1|ui.q2|ui.q9" --bench --perf --group-by=case'
# re-record the browser goldens (needs Firefox; python3 from nixpkgs):
python3 -I fixtures/record.py fixtures/review-expected.jsonl fixtures/review
python3 -I fixtures/record.py fixtures/taffy-grid ~/code/repos/rust/taffy/test_fixtures/grid
```

### Regression counts

|                                           | before any fix                          | after round 1                         |
| ----------------------------------------- | --------------------------------------- | ------------------------------------- |
| unit tests, LDC                           | 69 passed, **48 failed** (of 117)       | **120 passed**, 0 failed              |
| unit tests, DMD                           | 69 passed, **48 failed** (of 117)       | **120 passed**, 0 failed              |
| review CSS corpus (46 Firefox fixtures)   | 17 pass, 27 fail, 2 skip                | 44 pass, 0 fail, 2 skip (listed gaps) |
| Taffy grid corpus (592 fixtures, Firefox) | 188 pass, 67 fail (6 crashes), 339 skip | 224 pass, 23 fail, 345 skip           |

The 48 failing tests were exactly the new ones (`out/round1-before-ldc.txt`,
`out/round1-before-dmd.txt`); every inherited test passed before and after,
three of them with an updated expectation (below). The fixture logs are
`out/review-fixtures-before.txt` / `out/review-fixtures.txt` and
`out/taffy-fixtures-before.txt` / `out/taffy-fixtures.txt`.

What was added:

| file                                                                                        | what                                                                                                                                                                                                                                                                      |
| ------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/review_codex.d`                                                                        | codex's grid and geometry oracles (findings 1–18, 29, 32), plus focus, overlay and readiness oracles for findings 5, 6, 11                                                                                                                                                |
| `src/review_agy.d`                                                                          | agy's probes 1, 10–25, each inverted into the correct result; the CSS probes 2–9 and 15d are fixtures                                                                                                                                                                     |
| `src/review_invariants.d`                                                                   | over 22 pages × 7 widths and 300 fuzzed trees × 5 widths: cache on/off give the same layout _and_ draw list; every measure agrees with its arrange; determinism. And the flat data grid (C19): 500 → 2,000 baseline-aligned auto columns stays linear in queries and time |
| `src/css_fixtures.d`                                                                        | the fixture harness: an inline-style HTML subset → the core tree (`Grid`, boxes, Ahem text atoms), compared with a browser golden                                                                                                                                         |
| `src/review_fixtures.d`                                                                     | the two corpora, the open-gap list, the Taffy ratchet                                                                                                                                                                                                                     |
| `src/round1_bench.d`                                                                        | the ablation, the interaction trace, the shaping-cache session                                                                                                                                                                                                            |
| `fixtures/review/*.html`                                                                    | 46 fixtures in Taffy's gentest format: the reviewers' CSS cases and one per former deviation                                                                                                                                                                              |
| `fixtures/record.py`, `fixtures/review-expected.jsonl`, `fixtures/taffy-grid/shard-*.jsonl` | the Firefox 150.0.1 recorder and its goldens; `fixtures/spec-overrides.jsonl`, the two expectations that follow the spec instead                                                                                                                                          |

### The CSS oracle and the fixture corpus

The grid tests are now shaped for a corpus, as the oracle research
(`docs/research/ui-layout/`, from `css-grid-oracle-research.md`) proposes:

- **Input is HTML.** A fixture is a Taffy-gentest document: a `#test-root`
  with inline styles, text in Ahem (every glyph 10 × 10 px),
  `&ZeroWidthSpace;` as a break. `css_fixtures.d` parses the inline-style
  subset (grid templates with `repeat`, `minmax`, `fit-content`, spans,
  negative lines, areas, gaps, alignment with `safe`, `direction`, padding,
  border, `overflow: hidden`) and _skips with a reason_ anything else, never
  guessing.
- **Expectations are a golden in JSON Lines** (`schema: sparkles.css-grid-golden/0`; a header record, then one record per fixture, sharded under 450 KB — JSON Lines, because Prettier and `pretty-format-json` format JSON arrays in opposite ways):
  per fixture, the HTML, the engines' votes (`nodes`: border-box rects
  relative to the parent, unrounded; the resolved track lists), a `status`
  (`single-engine` now; `agreed`/`majority`/`disputed` once Chromium and
  WebKit vote) and an `exact` flag. Exact goldens must match after rounding
  edges; inexact ones (Gecko's 1/60 px app units) may differ by one unit at
  an edge, the research's §5.5 rule.
- **Spec overrides** are explicit and reviewed (`fixtures/spec-overrides.jsonl`):
  - `agy_many_fr_total`: 199 × `1fr` in 1000 px. Firefox measures the span
    as 1001.63 (app-unit snapping per track); the spec answer is 1000.
  - `codex_subgrid_empty_edge_padding`: **Firefox and the spec disagree; round 1
    follows the spec.** css-grid-2 §9 contributes a hypothetical item for an
    empty edge track, its span stretched to the edge and carrying the
    subgrid's padding: the `auto` track must hold 60 + 50 − 20 = 90 px.
    Firefox 150 omits the hypothetical item and gives 60. The reason for
    the spec: the owner's target is compliance, and Firefox is one engine;
    the override is one JSON entry to flip if Chromium and WebKit side with
    Firefox when they vote.
- Taffy's 592 grid fixtures run through the same harness (Firefox-recorded
  here, not Taffy's Chrome XML) as a ratchet: the pass count may not drop
  below 224.

### Fixes, by finding

Codex (C) and agy (A) numbers are their REVIEW.md findings; agy's probes
are `p`. "Test" is the oracle that failed before and passes now.

**Soundness of params (A1/p1, C31).** The rule: _a layout's, painter's or
message's params are a value the frame owns._ `Ui.keep` copies the value and
then every array reachable from it (recursively, through structs, static
arrays and `SumType`s) into `FrameStore`, a non-moving per-frame store; a
pointer, class, delegate, associative array or union holding indirections
is rejected at compile time (`ownable!T`). A slice of the caller's stack,
or a mutable array changed before layout, is read only during the call.
`Grid` keeps `const(Track)[]` fields. Tests: `review.agy.1.*` (stack
clobbered between build and layout: widths 10, 20; `int*`, delegate and
class params do not compile). Wording it implies for the spec, `AUT34`:
"A custom layout's or painter's params, and a message, are values: the core
copies them, and every array they reach, into the frame's storage when the
element is built; pointers, delegates, class references and associative
arrays are rejected at compile time. Nothing the caller owns is read after
the call returns." UI-Q8's "POD params" becomes "owned values"; `AUT5`
(no closure survives the frame) is unchanged and now also holds for data.

**The query cache (A2/p11, A3/p12, C8, C9, C12, C16).** Rebuilt on two rules:

- _A query has no side effects._ A height query of a container (and
  `ctx.enter`) establishes the container's width and the core undoes it
  when that query, or the custom call that entered, returns; publications
  made while measuring are undone too (`basisUndo`, `pubUndo`). Only
  `arrangeNode` commits a width, and only a publication made while
  arranging persists. So no answer depends on which queries ran before it.
- _An answer is keyed by everything it depends on_ — (node, query, width,
  context) in a per-frame hash map, where the context is the basis width
  of its container (only for subtrees with container lengths) and a hash of
  what was published into its subtree (`subPub`: XOR of publication hashes,
  updated along the ancestor chain). Nodes whose subtree holds a size-group
  member are not cached (the group spans the tree); leaves are not cached
  (a text's scan is cheaper than a lookup: `stats.leafC`).

The cache is no longer invalidated (nothing to invalidate), survives from
close to layout (close-time answers stay valid), and `dropLayoutCache`
forgets it. Baselines live in the same entries, with one fallback
everywhere (none means the bottom edge). Tests: `review.codex.8`,
`.16`, `.9.queriesLeaveNoContext`, `review.agy.11`, and the invariants
over pages and fuzzed trees (cache on and off: identical layout and draw
list).

_The bound_ that can be proved: each distinct (node, width, context) is
computed at most once per frame, so the work is the number of distinct
questions times a node's own work. It is not linear in general, and the
reviewers' shapes show why:

| shape (cached)                                           | distinct questions                                                        | measured                             |
| -------------------------------------------------------- | ------------------------------------------------------------------------- | ------------------------------------ |
| 3-width chain (C12), depth d                             | d² (level k asked at 2k − 1 widths), + 1: close measures the top directly | within d² + 1 at d = 3, 5, 7         |
| 3-width chain (p12a), fit-height, also measured at close | 2 · d²                                                                    | d = 2…8: within 2d²                  |
| 2-width chain of containers (p12b)                       | d(d + 1)/2                                                                | within; was exponential (14 → 1,760) |
| nested grids, depth d                                    | linear in d                                                               | see the report: unchanged            |

A quadratic number of distinct questions cannot be answered in linear
time by any cache; linearity needs a layout that asks each child at one
width (as `Grid` does).

**Measure/arrange agreement (A4/p15, C30).** One rule, `flowChildW`, gives
a flow box's child its width in both `arrangeFlow`/`arrangeOverlay` and
the height queries; a percent height against a `fit` (indefinite) height
behaves as `auto` in both; the close-time height is reused only where it
provably holds (`fitStable`: the subtree is fit-width throughout, or a
fixed width its content fits); a row distributes grow space with the same
integer remainder rule in measure and arrange. Text at width ≤ 0 is one
code point per line (min-content overflow), not one line. A container's
own width length resolves against the container _outside_ it (it was
circular), and its intrinsic width (containment: as if empty) reads its
own lengths at the provisional basis, so it does not change once arranged.
Test: `review.agy.15`, and `agreementViolations` over every page and the
fuzzed trees (it found both container bugs).

**Grid track sizing (A6/p2–p4, p7, p8, C13, C18, C29).**

- §6.6: the automatic minimum is zero for a scroll container, and for an
  item spanning several tracks of which one is flexible; the content-based
  minimum is clamped only by _fixed_ maxes (`fit-content()` is not one);
  the minimum is never below the item's own padding and border.
- Limited contributions clamp by fixed and `fit-content()` maxes (a second sum).
- Non-spanning items under a max-content constraint use the limited
  max-content contribution (Firefox, agy p4).
- The step that let non-affected tracks absorb space before the
  beyond-limits step is gone (it is in no draft; agy p3: min-content 500).
- Items crossing flexible tracks distribute by flex factor, equally when
  the factors sum to zero (the < 1 special case was invented).
- The size of an fr is a ratio, assigned cumulatively: tracks sum to the
  free space exactly (199 × `1fr` in 1000 is 1000; `10000fr` keeps its 100).
- `auto` stretching spreads the remainder exactly.
- Auto-repeat counts in closed form with the spec's 1 px floor (zero
  minimums repeat) and the line limit; an auto-repeat combined with a
  non-`<fixed-size>` track is an invalid template, so the axis is `none`,
  as browsers drop the declaration (agy p7 was invalid CSS; Firefox lays
  the items out in one implicit column).
- Under a max-content constraint, `fit-content()` behaves as max-content
  (Firefox, and Taffy's Chrome goldens agree; one scroll-container case still differs).
- Positions are exact fixed point — tracks, gaps (now fractional) and
  content alignment — and every _edge_ is rounded, so total = container and
  each edge is within ½ unit (C29's fractional gaps: x = 3).
- Overflowing content alignment is `unsafe` by default (centred overflow
  goes negative, as in Firefox) and `safe` aligns to the start; `space-*`
  fall back to start/center.
- Non-stretched items are `fit-content`: min(max-content, max(min-content,
  area)); a percent width or height is a percentage of the grid area, and
  cyclic (auto) in intrinsic sizing; `justify-self: baseline` falls back to start.

**Grid placement (A7/p5, p6, C1, C2, C14).** §8.5's steps in the spec's
order (definite in both axes, locked to the major axis, the implicit
grid's extent, the cursor). Lines resolve to indices that may be negative:
implicit tracks before line 1 are created (`grid-column: -5` in three
columns; `span 2 / 1`), with `grid-auto-columns`/`-rows` sizing them. Lines
clamp to ±10,000 (css-grid-2 §8.4; AUT25's hard cap). Occupancy is a hash
set of covered cells, so memory follows what items cover, not how far out
their lines are (C1: 60 items at row 2,000 or 30,000, no 1 MiB request); a
subgrid's inherited axes are clamped to its span and, when full, items
overlap the last cell as Firefox does (C2's crash). An empty grid has no
implicit track.

**Subgrid (A8/p9, p10, C17, C32).** A one-axis subgrid fills its area only
in the axis it subgrids; in the other it is sized and aligned as an item
(C17). Its own columns, when a host measures its rows, are solved by the
same `solve` at its own basis and width, with its gaps and auto-fit
collapse (p9, p10). A subgrid's own gap replaces the host's: half the
difference goes to the tracks beside each gap, in contributions and in
placement (Firefox: 40|20|40 with `column-gap: 0` → 50, 50). Empty edge
tracks get the spec's hypothetical items (above). An inner track of a
subgrid keeps the host's lines even over its padding (Firefox). The
participant walk stops at non-participants (agy's "rich card contents"
over-allocation). The publication carries each axis' gap:
`[nc, gap, (start, size)×nc, nr, gap, (start, size)×nr]`.

**RTL (C32).** `Grid.rtl` mirrors the columns (line 1 on the right).
Direction is a per-grid flag, not yet inherited through `Env`.

**Size groups (A11/p13, p24, C10).** A group's value is recomputed when
any basis, publication or visibility changed (an epoch), so it follows a
container's committed width (p13a: the 28 px label gets its 112 px); hidden
members do not count (p13b: "Hi" stays 2 wide); a member inside a member of
its own group takes its own width, which breaks the cycle (C10); the group
scope has its own field, so a subgrid can also be a group member (p24).
The ablation can switch back to Q9's table.

**memo, mapMsg, fragments (A5/p14, A15/p23, C24).** `mapMsg` is a scope,
not a node: a message records the mapping chain it was created under and
`dispatch` walks it. `memo` evaluates in the caller's slot (no wrapper
node) and records its key — `fn`, its arguments, the env, the surface, the
theme — and every store read `fn` made (`peekState`), so
`memoReusable(node)` is false once one of them changed. `ui.fragment(children:
…)` splices several children into the caller's slot, each keyed by its
index under it; `subgridForm` and `stickySections` use it, so label → value
and header → body are Tab and semantics order (and the form no longer needs
`rowDense`).

**Q9 interaction (C3–C7, C11, C15, A12–A14, A16, A17, p16–p18, p21, p22, p25).**

- _Hit testing follows paint during a FLIP_ (C4). The rule, from the
  animation survey (`comparison.md`, "Hit testing must pick a geometry"):
  `AUT7` dispatches against what was painted, so an element in a FLIP is
  hit at its presented rect, its subtree moving with it; exiting ghosts are
  inert. A FLIP also interpolates the element's own size (p18).
- _What cannot be seen cannot act_ (C5, p21): `dispatch` delivers nothing to
  a hidden or disabled element; at commit, focus held by a hidden or
  disabled element moves to the next focusable element in Tab order (the
  toolbar's "»"; ChooseByWidth's compact "Save").
- Overlays whose anchor is clipped out of sight (or hidden) are hidden:
  not painted, not hit (C6).
- `LaidOut.resultKnown`: a layout reading a sibling's published result
  sees it only once that sibling's own arrange ran (C11).
- Duplicate sibling keys are counted (`stats.duplicateKeys`, AUT19) and the
  repeat gets a distinct identity, with its subtree re-identified (C15).
- `ctx.hideSelf()`: a tooltip layer with nothing to show is not an open
  overlay (p22); `ctx.commitOpen`: a hidden "»" closes its menu (p22).
- z: in-flow children paint by `z` ascending (negative below), floating
  ones last; hit testing walks the same order backwards (p17).
- Virtual list: an empty list with a stale selection (C3); an anchor
  offset past a row that got shorter clamps to it (C7); a deleted anchor
  re-commits the row now at its index (p25); the thumb maths is 64-bit
  (p16e); the wheel is a prefix search (C20).
- AutoScroll: no bar in a one-cell viewport, the thumb clamped, no
  division by zero (p16d).
- Exit ghosts paint above the flow and _below_ overlays, inside the clip
  they were painted in; their text goes into the frame's text store (no
  literal aliasing ghost storage); finished ghosts and settled, unseen
  entries are reclaimed one by one (p18, A14, C25).
- Lengths saturate instead of wrapping (C29: ±33,554,431 px); `Pad` is
  `ushort`, negative padding is 0 (p16a/b); `fromW == toW` is a step; type
  and space steps outside the scale clamp (p16c).
- B's settle check hashes every (row, height), not total and count (C27's
  [1, 3] → [3, 1]).
- AUT25: `measure` nested past 48 levels sets `capacityExceeded` and
  degrades instead of asserting; scratch requests beyond 1 MiB get their own block.

### Expectations changed, and findings rejected

| finding / test                                                  | decision                                          | why                                                                                                                                                                                                                                   |
| --------------------------------------------------------------- | ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| C9's oracle (text max-content = 10 after queries at 10, 20, 10) | changed to 20                                     | Queries are side-effect free: what a later read sees is the committed context (here the provisional basis), with the cache on or off alike. Codex's own fix ("keep speculative resolution local to that context") implies this value. |
| C29 "middle `1fr` track keeps its cell"                         | rejected; the test asserts edges instead          | No rule keeps both every edge within ½ unit and every size monotone in the container width (exact edges at w = 2 are 0, ⅔, 1⅓, 2); the brief asks for cumulative edges.                                                               |
| C29 `Len.px(33_554_432)` exact                                  | changed to "saturates, stays positive"            | A length is ×64 in an `int`; the range is documented.                                                                                                                                                                                 |
| C1 row 20,000                                                   | changed to row 2,000 (exact) and 30,000 (clamped) | Browsers clamp the implicit grid to ±10,000 lines.                                                                                                                                                                                    |
| A6.4/p7 "auto-fill with an intrinsic sibling gives 10 repeats"  | rejected                                          | Invalid CSS: auto-repeat combines only with `<fixed-size>` tracks; browsers drop the declaration, and so does `Grid` now.                                                                                                             |
| A6.1/p2 "[22, 2]" for span-1 + span-2 flex                      | rejected; Firefox gives [200, 40] px              | Span-1 items in flexible tracks do go to step 4 (as the code did); the bug was the automatic minimum (C13).                                                                                                                           |
| A13.4/p16c `Len.fluid(24, 16)` is CSS `clamp`                   | rejected                                          | `Len.fluid` interpolates between its two ends; a descending pair is a length that shrinks as the basis grows (documented).                                                                                                            |
| q9.A.1 "the menu is still open after the »" hid                 | changed                                           | The host reopens it: a hidden » closes its menu (p22).                                                                                                                                                                                |
| q2 auto-fit sweep "Σ widths + rounded gaps = W"                 | changed to "the last edge = W"                    | Gaps stay fractional inside the solve; edges round.                                                                                                                                                                                   |
| subgrid card publication length                                 | changed                                           | The publication carries the gaps.                                                                                                                                                                                                     |

### Open (not fixed in round 1)

Design work for round 2 and later, with the findings that raise it:

- C15 (identity): positional identity across structural edits and
  reparenting, and a logical identity for an action moving from the
  toolbar to its menu; A12/p21's ChooseByWidth gives a control two
  identities (focus now follows, other state does not).
- C20: `HeightIndex.resize` drops every height on a count change; heights
  are not keyed by row key, width or font.
- C21 (bounded layout-time materialisation), C22 (editor, IME, accessibility
  capabilities), C23 (a typed read-only snapshot instead of `peekState`'s
  full `ElemState`), C25's nested exit snapshots, C28's real-shaper keys.
- A18: the other AUT25 caps still assert (open stack 64, text scratch 1 KiB,
  timeline lanes); AUT39 painters are not clipped; AUT40 widget constants
  are in units that mean a pixel on GUI.
- C19's remaining superlinear paths: dense placement restarting from the
  origin, the water-filling loop.

### CSS Grid Level 2 compliance: the former deviations, and open gaps

| former deviation                                                                        | now                                                                                                                                                                  |
| --------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1 no §12.1 re-run                                                                       | **open**: contributions are width-only; needs aspect ratios or orthogonal flows in the core first                                                                    |
| 2 `%` track against an indefinite size                                                  | closed: auto for intrinsic sizing, resolved against the result (fixture `dev_percent_indefinite`)                                                                    |
| 3 named lines, `span name`                                                              | **open**: placement needs a record wider than `LayoutData`'s four ints (now possible: params are owned, so a placement record can hold names)                        |
| 4 no implicit tracks before line 1                                                      | closed                                                                                                                                                               |
| 5 fit-content beyond limits, flex sums below 1                                          | closed (fixtures `dev_fit_content_beyond_limits`, `dev_flex_sum_below_one*`)                                                                                         |
| 6 baselines: first, row axis, span 1                                                    | partly: spanning items share their start row's baseline group; inline-axis baselines fall back to start; **open**: last baseline, Taffy's `baseline_multiline` cases |
| 7 subgrid gaps, inset during column sizing, line names                                  | gaps closed; **open**: line names; a container-relative subgrid inset during the host's column sizing still uses the build-time padding                              |
| 8 no margins, min/max sizes; scroll-container exception; non-stretched = min(max, area) | scroll exception and fit-content closed; **open**: margins and min-/max-width/height are absent from the core's `Lay` (125 Taffy fixtures skip on them)              |
| 9 one auto-repeat, integer `repeat` written out, `normal`, `space-*` remainders, `safe` | `space-*` and content `safe`/`unsafe` closed; one auto-repeat is CSS's own rule; **open**: self-alignment `safe`/`unsafe`, multi-track `grid-auto-*`                 |
| 10 indefinite height sized as max-content                                               | is the spec's behaviour (fixture `dev_indefinite_fr_rows`)                                                                                                           |
| 11 fixed point 1/64                                                                     | kept: exact goldens match; inexact ones are within one unit                                                                                                          |

Other open gaps the corpora show: absolutely positioned grid items (20
Taffy fixtures skip), `aspect-ratio` (12), percentage padding and gaps,
`overflow: scroll` gutters, vertical writing modes, `direction` inherited
through the environment. The 23 Taffy failures cluster in: zero and sub-1
flex sums under intrinsic sizing (4), baseline groups over several rows (5),
negative free space with gaps under `space-*` (3), percentage rows of an
indefinite grid (2), overlarge line and repeat clamping (4), a `fit-content`
scroll container (1), and spanning minmax items in an indefinite grid (4).

### Cost, with methodology

All numbers: LDC, `-b bench` (`-O3 -mcpu=native`, assertions kept), perf
counters, this host (32 cores), `results/round1-bench-ldc.txt`. Instruction
counts are the reliable column; times are medians. _Frame_ = reset + build

- layout + paint + commit.

**Methodology fixes.** The layout-only rows now drop the query cache
(`dropLayoutCache`) and `layOut` undoes the previous layout's committed
state (container widths, publications, visibility) before it starts, so
every iteration redoes a frame's work — agy p19's "0 rebases on repeat" is
now an oracle (`review.agy.19`). The length microbench passes its inputs
through `blackBox`, returns the sum through it and checks it. Every
ablation variant must present the same frame as "all on" (draw list, press
targets on a grid, focus order) before it is timed; every one did, on all
nine pages.

**Q9's option-A pages: the core over three rounds, and the ablation**
(instructions per frame):

| Q9 page          | Q9 core | Q2 core | round 1 | no cache | no counters | Q9 group table | no Q2 dispatch | no AUT19 check | no focus reconcile | lean   |
| ---------------- | ------- | ------- | ------- | -------- | ----------- | -------------- | -------------- | -------------- | ------------------ | ------ |
| 1 toolbar-30     | 63.7 k  | 70.4 k  | 83.6 k  | 82.1 k   | 83.4 k      | 83.6 k         | 83.4 k         | 81.9 k         | 83.5 k             | 81.7 k |
| 2 tooltips-200   | 481 k   | 529 k   | 678 k   | 620 k    | 678 k       | 679 k          | 676 k          | 668 k          | 678 k              | 665 k  |
| 3 showMore-100   | 462 k   | 523 k   | 633 k   | 612 k    | 631 k       | 633 k          | 633 k          | 624 k          | 633 k              | 622 k  |
| 4 panels-100     | 788 k   | 890 k   | 1.20 M  | 1.16 M   | 1.20 M      | 1.20 M         | 1.20 M         | 1.19 M         | 1.20 M             | 1.18 M |
| 5 autoScroll-100 | 124 k   | 159 k   | 198 k   | 196 k    | 197 k       | 198 k          | 197 k          | 193 k          | 198 k              | 190 k  |
| 6 virtual-1e5    | 112 k   | 130 k   | 165 k   | 154 k    | 164 k       | 165 k          | 164 k          | 162 k          | 164 k              | 161 k  |
| 9 sticky-20x50   | 946 k   | 1.15 M  | 1.49 M  | 1.47 M   | 1.48 M      | 1.49 M         | 1.48 M         | 1.43 M         | 1.49 M             | 1.41 M |
| 10 diagram       | 489 k   | 531 k   | 609 k   | 608 k    | 607 k       | 609 k          | 607 k          | 599 k          | 609 k              | 596 k  |
| 11 form-3x10     | 95.7 k  | 127 k   | 171 k   | 170 k    | 170 k       | 157 k          | 170 k          | 168 k          | 171 k              | 152 k  |

("lean" = no counters + Q9 group table + no Q2 dispatch + no AUT19 check +
no focus reconcile; the cache stays on.)

What this attributes, and what it does not:

- **The switches the reviewers named explain little.** Counters: ≈ 0.
  Q2's dispatch: ≈ 0. Participation instead of Q9's table: ≈ 0, except the
  form (−8%, the only page with groups). The cache: −1% to −9% when off —
  on Q9's pages it costs more than it saves, since they ask each element
  at one width. Round 1's duplicate-key check: −1% to −4%; focus
  reconciliation: ≈ 0. Everything together: −2% to −11%.
- **Most of the tax is structural**, outside any switch: the record grew
  192 → 232 → 256 B (round 1 added the group scope, the outer basis,
  `fitStable`, `arranged` and the presented rect); the z-ordered paint and
  hit walk; the undo bookkeeping that keeps queries free of side effects;
  copying params into the frame store. Round 1 made the core 25–79% more
  expensive than Q9's on Q9's own pages, and 15–35% more than Q2's. The
  next round needs a profile (no `perf` on this host's path) and a
  hot/cold record split before the ablation can name the rest.

**The interaction trace** (`results/round1-bench-ldc.txt`, "trace"): one
app (a 30-item overflow toolbar, ten tooltip labels, a 30-paragraph
auto-scroll, a 10,000-row virtual list, six FLIP cards), 59 host steps: a
resize sweep (21 frames), hover on, held and off, the menu opened, resized
twice while open and closed, a jump to row 5,000 and a settle, five rows
inserted and deleted above the viewport, an animation started,
retargeted mid-flight and a card exiting (25 frames). Replayed 15 times per
variant; each step's time is its fastest replay; checksums are compared
frame by frame.

| variant                           | passes for 59 frames | worst passes in a frame | frames correct on the first pass | p50 µs/frame | max µs/frame | trace ms | peak retained KiB |
| --------------------------------- | -------------------- | ----------------------- | -------------------------------- | ------------ | ------------ | -------- | ----------------- |
| A, all on                         | 59                   | 1                       | 59                               | 22.5         | 111.7        | 1.56     | 177               |
| A, no cache                       | 59                   | 1                       | 59                               | 21.3         | 107.0        | 1.49     | 169               |
| A, lean                           | 59                   | 1                       | 59                               | 22.5         | 113.5        | 1.56     | 177               |
| B                                 | 98                   | 6                       | 43                               | 16.4         | 170.6        | 1.65     | 94                |
| B, stable gutter + logical anchor | 83                   | 2                       | 46                               | 14.4         | 92.8         | 1.38     | 98                |

Every A variant presents exactly A's frames (59 of 59). B's tree differs
from A's by construction, so B is checked against itself: a frame is
correct on its first pass when settling does not change what it presents.

**Q9 A against B, re-tested on the trace.** B's per-pass frame is cheaper
(its views build less: no candidates, no hidden branches), so its p50 is
lower; but 13–16 of the 59 frames were wrong on their first pass and
needed up to 6 passes (B) or 2 (the fair B) to settle, so the work to the
first correct frame is A's 1 pass against B's 1.4–1.7 on average and up to 6. The fair B (a stable gutter removes the scroll-bar oscillation, a
logical anchor removes the insertion jump) settles in at most two passes
and its total is 12% below A's; its 13 first-pass-wrong frames are the
lagged reads that remain (the menu's overflow, the tooltip's truncation,
the viewport size). **The earlier conclusion survives with a correction:**
A is never wrong on frame one, which B cannot match even when fair; but A
is not cheaper — its median frame costs 1.4–1.6× B's, and its trace 13%
more than the fair B's. The decision stands on frame-one
correctness, not on cost.

**Q2's pages** (instructions per frame; _(layout)_ = layout alone, cold):

| page                                 | round 1                  | no cache                | before round 1           |
| ------------------------------------ | ------------------------ | ----------------------- | ------------------------ |
| dashboard, rows/columns              | 206 k (layout 116 k)     | —                       | 152 k (62 k)             |
| dashboard, Grid                      | 320 k (layout 233 k)     | 343 k (255 k)           | 229 k (140 k)            |
| form, size group                     | 147 k                    | —                       | 96 k                     |
| form, subgrid                        | 471 k                    | 616 k                   | 386 k                    |
| 12 cards, plain auto-fit             | 202 k                    | —                       | 138 k                    |
| 12 cards, subgrid rows               | 740 k                    | 928 k                   | 551 k                    |
| 24 fluid cards, GUI 1280             | 376 k (layout 292 k)     | 551 k (467 k)           | 259 k (158 k)            |
| 24 fluid cards, terminal 120         | 279 k (layout 208 k)     | —                       | 197 k (120 k)            |
| nested grids, depth 2 / 4 / 6        | 178 k / 319 k / 499 k    | 530 k / 2.03 M / 5.51 M | 180 k / 321 k / 463 k    |
| nested subgrids, depth 2 / 4 / 6     | 181 k / 339 k / 516 k    | 244 k / 512 k / 872 k   | 140 k / 283 k / 471 k    |
| 1,000 lengths: fixed / fluid / token | 25.5 k / 46.5 k / 79.4 k |                         | 27.5 k / 50.9 k / 93.0 k |

The "before" layout numbers were warm (no rebases, no lengths): the honest
layout cost of the 24-card page is 292 k, not 158 k. Grid is 1.6× the
equivalent rows and columns per frame (2.0× in layout); subgrid 3.2× a
size group. The cache now pays on every Q2 page (−7% on the dashboard, −32% on the
fluid cards, −91% on nested grids at depth 6), and the
nested cases are linear in depth with it: computed queries per frame for
grids 15, 22, 29, 37, 46, 55, 63, 72 at depths 1–8, subgrids 14, 21, 28,
35, 42 (`out/q2-report-ldc.txt`; before round 1, subgrids computed 59,
125, 215, 329 at depths 2, 4, 6, 8: quadratic, as codex found).

**The shaping cache, redone** (`round1.shaping`, `results/round1-shaping-ldc.txt`):
2,000 frames of a drag resizing back and forth with ±3 px jitter, 20 static
labels at three fluid type steps, six container-relative cards, and a chat
of 40 visible messages growing by one every five frames (400 messages,
some non-ASCII). The cache's rehash now keeps its use stamps (it marked
every entry as used, undercounting first uses).

| size quantum   | misses per frame | hit rate per frame | entries after the session | frames whose line breaks differ from unquantised |
| -------------- | ---------------- | ------------------ | ------------------------- | ------------------------------------------------ |
| none (1/64 px) | 11.26            | 86.4%              | 22,516                    | —                                                |
| 1/16 px        | 3.27             | 96.1%              | 6,535                     | 35 of 2,000                                      |
| **1/4 px**     | 0.99             | 98.8%              | 1,982                     | **130 of 2,000**                                 |
| 1/2 px         | 0.61             | 99.3%              | 1,211                     | 230 of 2,000                                     |
| 1 px           | 0.37             | 99.5%              | 749                       | 468 of 2,000                                     |

- Quantisation still pays: ¼ px cuts misses 11× and the session's entries
  11×. The cache has no eviction, so a chat session's memory grows with
  its vocabulary of (text, size) pairs either way.
- **It is not invisible** (codex was right): at ¼ px, 6.5% of frames break
  some line differently from the unquantised size. Whether that matters is
  a design question (the broken line is the one the quantised size draws
  consistently), but the claim "¼ px is invisible" is withdrawn.
- The text model is still the prototype's (½ em per code point); a real
  shaper's keys (font, fallback, features, script, direction) are open (C28).

### The protocol, re-evaluated

Of Q2's three proposed additions and five more:

| addition                              | after round 1                                                                                 | bugs it carried (finding)                                                                                                                 |
| ------------------------------------- | --------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| 1 intrinsic min/max-content queries   | needed (Grid, the automatic minimum, auto-fit)                                                | none of its own                                                                                                                           |
| 2 the baseline out-field              | needed; now cached with the height and with one fallback                                      | C16, p11                                                                                                                                  |
| 3 participation                       | needed for subgrid; **the source of most protocol bugs**                                      | C8 (stale ancestors), C10 (group cycles), p13b (hidden members), p14 (memo wrappers hid participants), p24 (one host field for two joins) |
| 4 containment (`container`, `enter`)  | needed; `enter` is now scoped to the call, a container's own width resolves outside it        | C9, p13a, and two circularities the fuzzer found                                                                                          |
| 5 handles to a participant's children | needed only by subgrid                                                                        | C10's "arbitrary handle queries"                                                                                                          |
| 6 publish with invalidation           | replaced: speculative while measuring, committed while arranging, versioned by a subtree hash | C8                                                                                                                                        |
| 7 re-entrant scratch                  | needed; requests beyond a chunk no longer assert                                              | C1                                                                                                                                        |
| 8 definiteness                        | needed                                                                                        | —                                                                                                                                         |

Round 1 added to the protocol: side-effect-free queries (the undo stacks)
and the keyed per-frame cache (both core-internal, `LAY13` made a
requirement), the params ownership rule, `ctx.hideSelf`, `ctx.commitOpen`,
`LaidOut.resultKnown`, `ui.fragment`, and four more handle queries that
only `Grid` uses (`resolveOf`, `widthOf`, `heightOf`, `clipsOf`). A layout
memo between `measure` and `arrange` is still missing: `Grid` solves twice
per frame or more.

**What a narrow per-axis subgrid interface would remove.** The general
mechanism lets any layout join any ancestor kind, read any grandchild and
publish any ints. Subgrid needs one thing: per subgridded axis, the host's
track lines (count, gap, start and size of each spanned track) handed to
the participant, and the participant's items' contributions handed back.
A core-owned, typed `SubgridAxis` record set by the host — with the
dependency (host → participant, per axis) known to the core — would remove
`paramsOf!Grid`, the generic child handles (`kidOf`/`countOf`/`dataOf` of
grandchildren), the untyped `publish`/`fromHost`, `enter` from the public
protocol, the publication hash (the core versions the record itself), and
the hand-written contribution walk; size groups would go back to a scoped
table (the ablation shows no cost difference). Participation's bugs above
would have no surface left.

### Round 2: what each alternative needs (not built)

- **Bounded layout-time materialisation** (C21, A12): an interface through
  which a layout asks the core to build a bounded range of a keyed source
  (rows `[i, j)`, a branch) during layout, with a budget per frame, stable
  keys that give the same identity as a top-down build, the parent's env
  and message scope preserved, and one commit; `AUT21` amended from "no
  element after the root closes" to "only through this interface, within
  its budget"; the query cache and side-effect-free measuring must cover
  materialised subtrees (a measure that materialises must either commit or
  roll the arena back).
- **A narrow subgrid interface**: the `SubgridAxis` record above; a
  participant flag per axis on the element; the core calling the host's
  contribution function for the participant's items; tests: every subgrid
  fixture, the participation bugs as regression oracles.
- **Grid in core**: a typed placement record per item (room for named
  lines and `span name`), margins and min/max sizes in `Lay` (needed by
  CSS regardless of where Grid lives), a layout memo for the solve between
  measure and arrange, and the core-owned subgrid record; the public
  custom-layout protocol shrinks back to `measure`/`arrange`/`intrinsic`/
  baseline. The cost case: the solve could be cached once per (node,
  width), roughly halving Grid's frame cost.

### Open questions for round 2

1. Firefox and the spec disagree on subgrid edge padding; which do we
   follow once Chromium and WebKit vote?
2. Should a container's own padding follow its own width (Q2's card) or
   its ancestor's (CSS container queries)? Round 1 kept the former and had
   to special-case its intrinsic width; the latter needs no special case.
3. Where does the remaining 20–60% of the Q2-and-round-1 tax on Q9's pages
   go? Needs a profile and the hot/cold record split.
4. Is ¼ px quantisation acceptable given 6.5% of frames break a line
   differently from the exact size?
5. Should the query cache skip cheap nodes more aggressively (it costs on
   Q9's pages, pays on Q2's)?
6. Margins and min-/max-sizes in the core: needed for compliance whichever
   way Grid goes; they touch every flow layout.

## The Q2 notes before round 1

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
(`sparkles-lazy-variadic-toolchain` at `a42bf923`).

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

```bash
cd docs/research/ui-authoring/experiments/ui-q9-grid
./run.sh 'dub test --compiler=ldc2 --skip-registry=all'   # 67 passed (out/test-ldc.txt)
./run.sh 'dub test --compiler=dmd  --skip-registry=all'   # 67 passed (out/test-dmd.txt)
./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i q2.report'   # the counts below
./run.sh 'dub test -b bench --compiler=ldc2 --skip-registry=all -- -i ui.q2 --bench --perf --group-by=case'
```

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

The clone is `~/code/repos/rust/taffy` at `497de49c`, made for this study.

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
