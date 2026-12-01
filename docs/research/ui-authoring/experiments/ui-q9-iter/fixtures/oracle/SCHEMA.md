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
  <corpus>/excluded.jsonl   {name, reason} per fixture of the source left out, and why
```

Every shard is JSON Lines: a **header** record, then one **fixture** record
per line, sorted by name. A corpus's shards share one header. A shard stays
under 450 KB. The records are canonical (sorted keys, ASCII only with
`\uXXXX` escapes, integral numbers as integers, others to six decimals), so a
regeneration diffs only where something changed.

## The header

| field      | meaning                                                                                   |
| ---------- | ----------------------------------------------------------------------------------------- |
| `schema`   | `"sparkles.css-grid-oracle/1"`; refuse anything else                                      |
| `corpus`   | the corpus name, the directory's name                                                     |
| `engines`  | `{engine: {"version", "ua"}}` for each engine that voted: `chromium`, `firefox`, `webkit` |
| `counts`   | `{"agreed", "majority", "disputed", "exact", "total"}` over the corpus                    |
| `dissent`  | `{engine: n}`: how often each engine was the odd one out                                  |
| `unstable` | `{engine: n}`: how many of each engine's votes are `unstable` (below)                     |
| `excluded` | how many fixtures of the source are left out (`excluded.jsonl` says which and why)        |
| `note`     | a human-readable summary of the geometry below                                            |

## A fixture record

| field          | always | meaning                                                                                                                                |
| -------------- | ------ | -------------------------------------------------------------------------------------------------------------------------------------- |
| `name`         | yes    | unique within the corpus                                                                                                               |
| `corpus`       | yes    | as in the header                                                                                                                       |
| `source`       | no     | where it came from: `taffy:test_fixtures/grid/<file>`, `wpt:css/css-grid/<path>`, `fuzz:<seed>`, …                                     |
| `fixture`      | yes    | the input tree (below): what to build                                                                                                  |
| `viewport`     | no     | the available space around the root (below)                                                                                            |
| `base`         | no     | `"ua"`: the page has no base stylesheet, only the UA's and WPT's Ahem (WPT, Ladybird); absent: Taffy's (below)                         |
| `wpt`          | no     | WPT's own check: `{"path", "kind", "checks", "failed": {engine: n}}`, its `data-expected-*` assertions and how many each engine failed |
| `ladybird`     | no     | as `wpt`, for a Ladybird layout input                                                                                                  |
| `fuzz`         | no     | `{"seed", "target", "signature", "original"}`: the generated fixture this one was shrunk from, and why it was kept                     |
| `html`         | yes    | `fixture` (inside `viewport`) rendered as HTML, the exact markup every engine laid out                                                 |
| `features`     | yes    | sorted feature tags (below), to skip and count what an engine does not support yet                                                     |
| `status`       | yes    | `agreed`, `majority` or `disputed` (below)                                                                                             |
| `agree`        | no     | the engines in the winning class (all three, or two)                                                                                   |
| `dissent`      | no     | `majority` only: the engines outside it (one engine)                                                                                   |
| `dissentDelta` | no     | `{engine: px}`: the dissenter's worst edge difference from the golden (`null` if it failed)                                            |
| `exact`        | yes    | every agreeing engine's unrounded boxes are integers, and identical                                                                    |
| `expected`     | no     | the golden; absent when `disputed` without an approved override                                                                        |
| `votes`        | yes    | `{engine: {"nodes", "origin"?, "columns", "rows", "unstable"?, "first"?}}` or `{engine: {"error"}}`: each engine's raw measurement     |
| `override`     | no     | `{"review", "why", "spec"?}` when `spec-overrides.jsonl` has an entry; `review` is `proposed` or `approved`                            |

`expected` holds:

| field         | meaning                                                                                                                                                        |
| ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `edges`       | **the golden.** Integers `[l, t, r, b]` per node: each border-box edge rounded (`floor(v + 0.5)`) in page coordinates, relative to the root's rounded top-left |
| `nodes`       | `[x, y, w, h]` per node, unrounded: the per-edge median of the agreeing engines, relative to the parent's border box                                           |
| `columns`     | the root's resolved `grid-template-columns`, from the first agreeing engine in the order chromium, webkit, firefox                                             |
| `rows`        | likewise for `grid-template-rows`                                                                                                                              |
| `tracksAgree` | whether every agreeing engine resolved the same track lists (Firefox serialises some clamped lines differently)                                                |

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
  fixture then has `expected.edges` (and `nodes`) from the override and
  `exact: true`. A `proposed` override is shown in `override` but supplies
  nothing: skip the fixture and count it.

The spec overrides a majority only through an approved override as well; the
record then keeps its vote `status` and carries the override's `expected`.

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

- **Text** is Ahem at 10 px with `line-height: 1`: every glyph is a 10 × 10
  box, `U+200B` is a break opportunity, a space is a 10 px break. A text run
  never is whitespace only; its edges are trimmed and inner whitespace
  collapsed to one space, as `white-space: normal` lays it out.
  In a `"ua"` fixture text runs are verbatim, whitespace included (it is
  significant in inline content), and fonts are whatever its style says
  (WPT's tests use `font: 10px/1 Ahem` or similar).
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
`fit-content`, `intrinsic-track`, `subgrid`, `masonry`, `non-ahem-font`
(text in a font other than Ahem: its metrics are the platform's, not
10 × 10 glyphs). `subpixel` is added by the vote, not the fixture: the golden is
not `exact` (some agreeing engine put an edge off the pixel grid), so compare
it with the 1 px tolerance.

New tags may appear (an additive change); treat an unknown tag as
unsupported.

## `spec-overrides.jsonl`

One object per line:

| field    | meaning                                                                          |
| -------- | -------------------------------------------------------------------------------- |
| `name`   | the fixture                                                                      |
| `corpus` | its corpus                                                                       |
| `edges`  | the expected `[l, t, r, b]` per node, as in `expected.edges`                     |
| `why`    | the reasoning, engine by engine                                                  |
| `spec`   | the section of css-grid-2 (or css-align-3, …) it follows                         |
| `review` | `proposed` (written by the oracle's author, waiting for the owner) or `approved` |

## Raw runs (the harness's output, not committed)

One JSON object per engine and corpus: `{"engine", "version", "ua",
"corpus", "calibration", "timing", "fixtures": {name: {"nodes", "origin"?,
"columns", "rows", "first"?} | {"error"}}}`, `nodes` as in `votes`. The vote reads
three of them and writes the shards above.

## Versions

- `sparkles.css-grid-oracle/1` (this page): three-engine votes, fixture
  trees, edges. Revised additively since its first commit: `unstable`
  and `first` in votes; `base`, `wpt`, `ladybird`, `fuzz` in records. One
  change was not additive: the header's `excluded`, briefly a
  `{name: reason}` object, is now a count, and the reasons moved to
  `excluded.jsonl`.
- `sparkles.css-grid-golden/0` (round 1, `../taffy-grid/`,
  `../review-expected.jsonl`): Firefox only, HTML only, unrounded `nodes`.
  It differs from this schema's Taffy goldens in one fixture,
  `grid_absolute_resolved_insets`, whose multi-line `<link>` round 1's
  recorder did not replace: it was laid out without the base stylesheet.
