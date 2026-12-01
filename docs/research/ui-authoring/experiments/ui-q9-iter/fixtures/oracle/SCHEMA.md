# The CSS Grid oracle's goldens: `sparkles.css-grid-oracle/1`

Expected layouts for the UI-Q9 grid engine, voted by Chromium, Firefox and
WebKit. They are written by the oracle tool
(`docs/research/ui-layout/experiments/css-grid-oracle/tool/`, see its README)
and read by the engine's fixture tests. This page is the contract between
the two; a change to it is additive, or bumps the version in `schema`.

## Files

```text
oracle/
  SCHEMA.md                 this page
  spec-overrides.jsonl      expectations chosen from the spec, each reviewed by the owner
  <corpus>/shard-NN.jsonl   the goldens of one corpus (taffy-grid, wpt-check-layout, …)
  <corpus>/excluded.jsonl   {name, reason, outOfScope?} per fixture of the source left out, and why
```

Every shard is JSON Lines: a **header** record, then one **fixture** record
per line, sorted by name. A corpus's shards share one header. A shard stays
under 450 KB. The records are canonical (sorted keys, ASCII only with
`\uXXXX` escapes, integral numbers as integers, others to six decimals), so a
regeneration diffs only where something changed.

## The header

| field        | meaning                                                                                   |
| ------------ | ----------------------------------------------------------------------------------------- |
| `schema`     | `"sparkles.css-grid-oracle/1"`; refuse anything else                                      |
| `corpus`     | the corpus name, the directory's name                                                     |
| `engines`    | `{engine: {"version", "ua"}}` for each engine that voted: `chromium`, `firefox`, `webkit` |
| `counts`     | `{"agreed", "majority", "disputed", "exact", "tier", "total"}` over the corpus            |
| `dissent`    | `{engine: n}`: how often each engine was the odd one out                                  |
| `unstable`   | `{engine: n}`: how many of each engine's votes are `unstable` (below)                     |
| `excluded`   | how many fixtures of the source are left out (`excluded.jsonl` says which and why)        |
| `overrides`  | `{review: n}`: how many records carry an override, by `review`                            |
| `outOfScope` | `{mode: n}`: how many records need each out-of-scope mode (below)                         |
| `note`       | a human-readable summary of the geometry below                                            |

## A fixture record

| field          | always | meaning                                                                                                                                                                           |
| -------------- | ------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `name`         | yes    | unique within the corpus                                                                                                                                                          |
| `corpus`       | yes    | as in the header                                                                                                                                                                  |
| `source`       | no     | where it came from: `taffy:test_fixtures/grid/<file>`, `wpt:css/css-grid/<path>`, `fuzz:<seed>`, …                                                                                |
| `fixture`      | yes    | the input tree (below): what to build                                                                                                                                             |
| `viewport`     | no     | the available space around the root (below)                                                                                                                                       |
| `base`         | no     | `"ua"`: the page has no base stylesheet, only the UA's and WPT's Ahem (WPT, Ladybird); absent: Taffy's (below)                                                                    |
| `wpt`          | no     | WPT's own check: `{"path", "kind", "checks", "failed": {engine: n}}`, its `data-expected-*` assertions and how many each engine failed                                            |
| `ladybird`     | no     | as `wpt`, for a Ladybird layout input                                                                                                                                             |
| `fuzz`         | no     | `{"seed", "target", "signature", "original"}`: the generated fixture this one was shrunk from, and why it was kept                                                                |
| `html`         | yes    | `fixture` (inside `viewport`) rendered as HTML, the exact markup every engine laid out                                                                                            |
| `features`     | yes    | sorted feature tags (below), to skip and count what an engine does not support yet                                                                                                |
| `status`       | yes    | `agreed`, `majority` or `disputed` (below)                                                                                                                                        |
| `agree`        | no     | the engines in the winning class (all three, or two)                                                                                                                              |
| `dissent`      | no     | `majority` only: the engines outside it (one engine)                                                                                                                              |
| `dissentDelta` | no     | `{engine: px}`: the dissenter's worst edge difference from the golden (`null` if it failed)                                                                                       |
| `exact`        | yes    | every agreeing engine's unrounded boxes are integers, and identical                                                                                                               |
| `expected`     | no     | the golden; absent when `disputed` without an approved override                                                                                                                   |
| `votes`        | yes    | `{engine: {"nodes", "origin"?, "columns", "rows", "unstable"?, "first"?, "lines"?}}` or `{engine: {"error"}}`: each engine's raw measurement (`lines`: tier fixtures only, below) |
| `override`     | no     | `{"review", "why", "spec"?, "follows"?, "decided"?, "decision"?}` when `spec-overrides.jsonl` has an entry; `review` is `proposed`, `approved` or `rejected`                      |
| `outOfScope`   | no     | sorted modes outside Grid compliance the fixture needs (below): report it as "out of scope: <mode>", not as a skip or a failure                                                   |
| `tier`         | no     | the fractional-font tier's record (below): why the fixture is in it, the probe, which engines did not vote                                                                        |

`expected` holds:

| field         | meaning                                                                                                                                                        |
| ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `edges`       | **the golden.** Integers `[l, t, r, b]` per node: each border-box edge rounded (`floor(v + 0.5)`) in page coordinates, relative to the root's rounded top-left |
| `nodes`       | `[x, y, w, h]` per node, unrounded: the per-edge median of the agreeing engines, relative to the parent's border box                                           |
| `columns`     | the root's resolved `grid-template-columns`, from the first agreeing engine in the order chromium, webkit, firefox                                             |
| `rows`        | likewise for `grid-template-rows`                                                                                                                              |
| `tracksAgree` | whether every agreeing engine resolved the same track lists (Firefox serialises some clamped lines differently)                                                |
| `tier`        | tier fixtures only: `{"rule", "voters", "edges", "median", "lo", "hi", "lines"}`, the gate of "The fractional-font tier" (below); it replaces the edge rule    |

**Unstable votes.** The harness measures every fixture twice: as loaded, and
again after laying the root out from scratch. The second measurement is the
vote. When the two differ, the vote has `unstable: true` and the first
measurement as `first`: the engine's layout depended on what came before,
so treat its vote with suspicion (WebKitGTK 2.54 on two Taffy fixtures).
`columns` and `rows` are `null` when the fixture opts out of them
(`data-test-resolved-track-lists="false"`).

**Node order.** Nodes are the root and then every descendant element of the
fixture tree, in pre-order (text runs are not nodes). The root is always at
`(0, 0)`; its `votes.*.origin` says where the engine put it in the page (a
root margin moves it).

### How to compare (the edge rule)

Compare **edges, never widths.** Lay out the fixture, compute each node's
absolute border-box edges, round each edge, subtract the root's rounded
origin, and compare with `expected.edges`:

- `exact: true` — equality is required (at unit 1, or at unit 10 after
  dividing by 10: Ahem fixtures are multiples of 10 wherever they are exact).
- `exact: false` — each edge may differ from the golden by at most 1 px.
  Gecko works in 1/60 px, Blink and WebKit in 1/64 px, so their unrounded
  values differ even when they agree.

Rounding widths accumulates error: three 33.333 px columns round to 33 + 33 +
33, but their edges round to 0, 33, 67, 100.

### `status`

- `agreed`: all three engines produced the same edges. A hard golden.
- `majority`: two of three agree; `dissent` names the third (its layout
  differs, or it failed: `votes.<engine>.error`). The majority is the
  golden, and it gates like an agreed one.
- `disputed`: no two engines agree. There is no golden, unless an entry in
  `spec-overrides.jsonl` with `review: "approved"` supplies one; such a
  fixture then has `expected.edges` (and `nodes`) from the override. Its
  `exact` is true unless the layout the override `follows` is off the pixel
  grid (both `grid_span_13_*` and the abspos override are: compare them with
  the 1 px tolerance, and their `features` carry `subpixel`). A `proposed`
  override is shown in `override` but supplies nothing: skip the fixture and
  count it. A `rejected` one (the owner decided against it, `decision` says
  why) supplies nothing either and is kept for the record: the vote's own
  golden, if any, gates as usual.

The spec overrides a majority only through an approved override as well; the
record then keeps its vote `status` and carries the override's `expected`.

### `outOfScope`

Fixtures that need something the engine does not lay out yet are outside
its scope for now. `outOfScope` names each need, decided from the fixture
tree (computed `display` with the UA's defaults and blockification,
inherited fonts and line heights, never from a vote); report such a fixture
as "out of scope: <label>", not as a skip.

**In scope, so never labelled:** Grid, flex and block layout around it;
lines of atoms (`inline-block`, `inline-grid`, `inline-flex`, sized fixed or
by their own layout) and Ahem text, with the strut, `line-height` and
`vertical-align: baseline` (or a length, which only moves the baseline: the
atom form of Ahem text uses `-0.2em`), in horizontal and vertical writing
modes; `<br>` as a forced break; anonymous blocks around lines beside
blocks; a floated test root (alone, so shrink-to-fit); and `line-clamp`
(`-webkit-line-clamp` on `display: -webkit-box`) over such lines. A lone
text run in a block container, or directly in a grid or flex container (an
anonymous item), is the engine's text leaf whatever its font: the
`non-ahem-font` feature tag, not a label, says when it is not Ahem. So
`css-grid/subgrid/auto-track-sizing-001#1`…`#5`, a run of `monospace` text alone
in a subgrid, is in scope: `monospace-text` names only text in lines.

The labels:

| label             | when                                                                                                                                                                                           |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `dejavu-text`     | lines (atoms, `<br>`, inline boxes, or text beside blocks) holding text, or a space between two things on a line, in a proportional font other than Ahem (DejaVu Sans, the UA's): its advances |
| `dejavu-metrics`  | such lines whose strut is in such a font and its ascent and descent place the baseline: `line-height: normal`, or a non-zero `line-height` beside atoms or in a fixture aligning by baseline   |
| `monospace-text`  | either of the two above in a monospace font (`monospace`, `* Mono`)                                                                                                                            |
| `inline-box`      | a non-atomic inline box (`display: inline`, or a UA-inline tag such as `span` or `i` in a `"ua"` fixture, not blockified), other than `<br>`                                                   |
| `block-in-inline` | a block-level box inside an inline box (the inline box splits around it)                                                                                                                       |
| `text-indent`     | a non-zero `text-indent` (inherited) on a box holding lines or text                                                                                                                            |
| `vertical-align`  | a keyword other than `baseline` (`middle`, `top`, `sub`, …) on an atom or inline box                                                                                                           |
| `float`           | a float in a block container, other than the test root (a float that is a flex or grid item, or absolutely positioned, is not one)                                                             |
| `multicol`        | `column-count` or `column-width` other than `auto` on a block container                                                                                                                        |
| `table`           | `display: table*`, or a table tag in a `"ua"` fixture                                                                                                                                          |
| `webkit-box`      | `display: -webkit-box` without a line clamp                                                                                                                                                    |
| `sticky`          | `position: sticky` (deferred to the scrolling design)                                                                                                                                          |
| `pseudo-element`  | an element or the viewport carries pseudo-element rules (`pseudo`: `::first-letter`, `::first-line`, …)                                                                                        |

At `font-size: 0` no text or strut has an extent, so none of the three font
labels applies. New labels may appear (additively). `excluded.jsonl` carries
the same field where the exclusion names such elements: `replaced` (`img`,
`canvas`, …), `form-control` (`input`, `button`, `fieldset`, …) and `table`.

## The fractional-font tier

A fixture whose inputs give some element a **fractional resolved font size
or line-height** (13.445 px, or `line-height: 1.3` of a 15 px font) cannot be
held to the plain rule: Gecko's 1/60 px against Blink's and WebKit's 1/64 px
accumulate across a line of fractional advances, and WebKitGTK snaps Ahem's
advances at a fractional size to whole pixels. Such a fixture is in the
tier:

- **Entry is decided from the inputs only.** The tool resolves every
  element's `font-size` and `line-height` statically (inheritance, Taffy's
  `#test-root` 10 px/1, UA tag defaults, `em`, `%`, keywords, `calc()` with
  container query units against a container of declared width). Never from
  an engine's layout, never because a vote or a test failed. A fixture with
  a value the analysis cannot resolve, or with a font other than Ahem
  (`non-ahem-font`), is not in the tier. A tier fixture has the feature tag
  `fractional-font` (and `subpixel`), `exact: false`, and a `tier` record:
  `{"why", "sizes", "glyphSizes", "probe", "excluded"?}`: the fractional
  values that put it there (`"node 2: font-size 13.445378px"`), every font
  size its elements resolve to, the sizes at which it lays out visible glyphs
  (anything but U+200B), each engine's probe at each size, and why an engine
  did not vote.
- **The probe.** The calibration probe that opens every run also lays out,
  at every font size of the corpus's tier fixtures, Ahem `H` and `HHHH`, and
  one and four 1em `inline-block` atoms. For each kind the advance is a
  quarter of the run of four: it must be the size within 1/64 px, and the
  single box must measure that advance within 1/64 px. An engine votes on a
  tier fixture only if the atoms pass at every size the fixture uses, and
  the glyphs at every size where it lays out glyphs. (Gecko keeps a font
  size in 1/60 px, which passes; WebKitGTK 2.54's whole-pixel Ahem advances
  and Chromium 156's at sizes where they drift by 1/64 px or more do not.)
  The probe values are `tier.probe.<engine>.<size>` =
  `[H, HHHH, atom, four atoms]`, and the reason an engine did not vote is in
  `tier.excluded.<engine>`.
- **Line counts.** For every element that lays out inline content (text, or
  inline-level children), each engine reports how many lines it laid out
  (`votes.<engine>.lines`, `[[node, count], ...]`; a line holding only a
  U+200B counts). The voters' counts must
  be identical: one of three that differs does not vote (`tier.excluded`);
  two that differ leave the fixture `disputed`. The golden's are
  `expected.tier.lines`, and **an engine under test must match them
  exactly**.
- **The golden** is the per-edge median of the voters' unrounded,
  root-relative edges, recorded with every voter's edges
  (`expected.tier.edges.<engine>`) and the median (`expected.tier.median`):
  - three voters (`rule: "median"`): the median of three. Every voter must
    be within 1 px of it at every edge; one that is not dissents, and the
    other two are voted as a pair.
  - two voters (`rule: "pair"`): their midpoint. The stricter rule applies:
    the two must be within 1 px of each other at every edge (else the
    fixture is `disputed`), and the engine under test must be **within 1 px
    of each voter**, not merely of the midpoint.
  - fewer than two: `disputed`, no golden.

  `status` is `agreed` with three voters, `majority` with two (`dissent`
  names the third, whether it was outside the median or did not vote).

- **The gate**: for every node and edge, the engine's unrounded edge `e`
  (relative to the root's unrounded top-left) satisfies
  `expected.tier.lo ≤ e ≤ expected.tier.hi` (with 1e-6 slack), where
  `lo`/`hi` are `median ∓ 1` for three voters and `max(voters) − 1` /
  `min(voters) + 1` for two; and the line counts equal
  `expected.tier.lines`. `expected.edges` holds the rounded median, for
  display and drift reports only.
- **The bias check** (part B's). A 1 px window per edge admits a layout
  that is systematically half a pixel off (a whole-pixel-snapped font, a
  floored line-height); this catches it. Over all tier fixtures of all
  corpora, separately for horizontal (`l`, `r`) and vertical (`t`, `b`)
  edges:
  - **The edges.** Every gated edge where the fixture's voters' edges are
    not all integral. A pair-voted fixture counts like any other: its
    median is the voters' midpoint, so each of its two voters deviates
    from it by half their difference, in opposite directions.
  - **The means.** `m`, the mean of the engine's signed errors `e − median`
    over those edges; and for each engine that voted, `m_v`, the mean of
    its own `edge − median` over the edges of the fixtures it voted on.
    `W = max |m_v|` is the voters' worst bias.
  - **The rule.** With at least 200 such edges per axis,
    `|m| ≤ min(max(0.1, W), W + 0.05)`: the engine is no more biased than
    the most biased browser, or than 0.1 px when every browser is within
    that, and never more than 0.05 px past the most biased browser. With
    `W ≥ 0.1` the bound is `W`; with `W ≤ 0.05`, `W + 0.05`; between, 0.1.
    An absolute ±0.1 px would be stricter than the browsers themselves
    (on `engine-utopia`, Chromium's vertical mean is −0.285 px and
    Firefox's +0.176).

  Report `m`, every `m_v`, the bound and the count with the tier's results.

## The fixture tree

```json
{
  "attrs": [["id", "test-root"]],
  "style": [
    ["display", "grid"],
    ["width", "100px"]
  ],
  "children": [
    { "style": [["grid-column", "span 2"]], "children": ["HH​HH"] },
    {}
  ]
}
```

An element is an object:

| field      | meaning                                                                                    |
| ---------- | ------------------------------------------------------------------------------------------ |
| `tag`      | absent for `div`; WPT and Ladybird fixtures use others (`span`, `p`, …)                    |
| `attrs`    | `[name, value]` pairs other than `style`, in source order (`id`, `class`, `data-*`)        |
| `style`    | the inline style as `[property, value]` pairs in source order; the last one of a name wins |
| `children` | elements and text runs (strings), in order                                                 |
| `pseudo`   | harvested pages only: `[[pseudo-element, [[property, value], …]], …]` (below)              |

- **Text** is Ahem at 10 px with `line-height: 1`: every glyph is a 10 × 10
  box, `U+200B` is a break opportunity, a space is a 10 px break. A text run
  never is whitespace only; its edges are trimmed and inner whitespace
  collapsed to one space, as `white-space: normal` lays it out.
  In a `"ua"` fixture text runs are verbatim, whitespace included (it is
  significant in inline content), and fonts are whatever its style says
  (WPT's tests use `font: 10px/1 Ahem` or similar).
- **Pseudo-element rules** (`pseudo`): the page's cascaded declarations for
  an element's `::first-letter`, `::first-line`, `::marker`, … (a legacy
  `:first-line` is written `::first-line`), sorted by pseudo-element.
  `html` renders them as a `<style>` before the body, each element named by
  its path from the root (`#test-root > :nth-child(2)::first-letter`). The
  viewport may carry its own: the root's parent's (`.viewport::first-line`).
  A fixture holding any is labelled `pseudo-element`. `::before` and
  `::after` never appear: generated content is off in the harvested page
  and in every fixture.
- **The base stylesheet** is Taffy's gentest `test_base_style.css`, which the
  tool copies into every page: every `div` is `display: flex`,
  `position: relative`, `box-sizing: border-box`, with zero margin, padding
  and border (`border: 0 solid`); the root is `position: absolute` at the
  page's top-left. A fixture's inline style overrides it. The body has class
  `border-box ltr`.
- **A `"ua"` fixture** has no base stylesheet: elements keep the UA's
  defaults (`div` is `display: block`, `box-sizing: content-box`), and the
  page carries only WPT's `Ahem.ttf` as `font-family: Ahem`. Its `style` is
  the cascaded result of the original test's stylesheets (every matched
  author declaration, as longhands; the root also carries what it inherited
  from outside the fixture). Its `viewport` is a `display: block;
position: relative` box of the original parent's content width (and
  height, when that was definite), writing mode and direction. Its html is
  rendered without indentation.
- **`viewport`**, when present, is the `.viewport` element (attributes and
  style, no children) that wraps the root: `display: flex;
align-items: start; justify-content: start; width: max-content;
height: max-content`, unless its style says otherwise. It sets the space
  available to the root (`width: 400px` lays the root out in 400 px). It is
  not a node.

Values are CSS text: an engine parses `grid-template-columns` and the rest
itself. A property it does not support is a reason to skip the fixture (tag
it, or check `features`), never to guess.

## Feature tags

`grid`, `flex`, `block`, `non-grid-root` (the root is not a grid
container), `display-none`, `display-contents`, `text`, `abspos`, `insets`,
`position-static`, `aspect-ratio`, `overflow-clip`, `overflow-scroll`,
`scrollbar-gutter`, `vertical-writing-mode`, `rtl`, `content-box`,
`margin`, `auto-margin`, `padding`, `border`, `min-max-size`,
`intrinsic-size` (a `min-content`/`max-content`/`fit-content` width or
height), `percent`, `percent-padding`, `percent-gap`, `calc`, `gap`,
`self-alignment`, `content-alignment`, `baseline`, `last-baseline`,
`areas`, `named-lines`, `named-line-placement`, `span`, `span-name`,
`negative-line`, `dense`, `column-flow`, `auto-repeat`, `fr`, `minmax`,
`fit-content`, `intrinsic-track`, `subgrid`, `masonry`, `fractional-font` (the
fractional-font tier, above), `non-ahem-font`
(text in a font other than Ahem: its metrics are the platform's, not
10 × 10 glyphs). `subpixel` is added by the vote, not the fixture: the golden is
not `exact` (some agreeing engine put an edge off the pixel grid), so compare
it with the 1 px tolerance.

New tags may appear (an additive change); treat an unknown tag as
unsupported.

## `spec-overrides.jsonl`

One object per line:

| field      | meaning                                                                                                             |
| ---------- | ------------------------------------------------------------------------------------------------------------------- |
| `name`     | the fixture                                                                                                         |
| `corpus`   | its corpus                                                                                                          |
| `edges`    | the expected `[l, t, r, b]` per node, as in `expected.edges`                                                        |
| `why`      | the reasoning, engine by engine                                                                                     |
| `spec`     | the section of css-grid-2 (or css-align-3, …) it follows                                                            |
| `review`   | `proposed` (written by the oracle's author, waiting for the owner), `approved` or `rejected` (decided by the owner) |
| `follows`  | the engine whose layout it adopts, or `spec`                                                                        |
| `decided`  | the date the owner decided it (`approved` and `rejected` only)                                                      |
| `decision` | a rejected override: the owner's reason, in one line                                                                |

## Raw runs (the harness's output, not committed)

One JSON object per engine and corpus: `{"engine", "version", "ua",
"corpus", "calibration", "timing", "fixtures": {name: {"nodes", "origin"?,
"columns", "rows", "first"?, "lines"?} | {"error"}}}`, `nodes` as in `votes`. The
calibration is `{"box", "text", "dpr", "sizes": [[size, H, HHHH, atom, four atoms], ...]}`
(the tier's probe). The vote reads three of them and writes the shards above;
`revote` rebuilds goldens from the votes they hold instead.

## Versions

- `sparkles.css-grid-oracle/1` (this page): three-engine votes, fixture
  trees, edges. Revised additively since its first commit: `unstable`
  and `first` in votes; `base`, `wpt`, `ladybird`, `fuzz` in records.
  On 2026-11-30: `rejected`, `follows`, `decided`, `decision` in overrides;
  `outOfScope` in records, excluded records and the header; the
  fractional-font tier (`tier`, `expected.tier`, `lines` in votes, the
  `fractional-font` tag, `counts.tier`); the header's `overrides`. One
  change was not additive: the header's `excluded`, briefly a
  `{name: reason}` object, is now a count, and the reasons moved to
  `excluded.jsonl`.
  Later on 2026-11-30, when the owner widened the engine's scope, the
  `outOfScope` labels were made precise: `inline` and `line-clamp` are gone
  (atomic lines, `<br>`, a floated root and line clamping are in scope),
  `float` names only a float that is not the test root, and `dejavu-text`,
  `dejavu-metrics`, `monospace-text`, `inline-box`, `block-in-inline`,
  `text-indent` and `vertical-align` are new. The field's shape did not
  change: a reader that reports labels as given is unaffected. Then, additively, `pseudo` on
  fixture elements and the `pseudo-element` label: the harvest had dropped
  pseudo-element rules, so `grid-container-ignores-first-letter-001#6` and
  `#10` were one fixture of plain text.
  Later still, the bias check's bound became relative to the voters' own
  worst bias (`min(max(0.1, W), W + 0.05)`), in place of an absolute
  ±0.1 px that Chromium and Firefox miss vertically; the records did not
  change.
- `sparkles.css-grid-golden/0` (round 1, `../taffy-grid/`,
  `../review-expected.jsonl`): Firefox only, HTML only, unrounded `nodes`.
  It differs from this schema's Taffy goldens in one fixture,
  `grid_absolute_resolved_insets`, whose multi-line `<link>` round 1's
  recorder did not replace: it was laid out without the base stylesheet.
