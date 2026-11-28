# UI-Q9 Q2: lengths evaluated by layout, CSS Grid as a custom layout, subgrid

This is a throwaway prototype built on the UI-Q9 geometry prototype
(`../ui-q9-geometry/`), by way of `../ui-q9-grid/` (the Q2 work, which round 1
started from). Q9's notes are kept here as `NOTES-q9.md`. Round 1's brief is
`BRIEF-round1.md`; its results are the next section.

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
