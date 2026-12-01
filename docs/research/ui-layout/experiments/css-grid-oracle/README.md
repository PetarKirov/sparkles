# CSS Grid oracle

The oracle behind [A CSS Grid oracle](../../css-grid-oracle.md): fixtures as
language-neutral trees, laid out by Chromium, Firefox and WebKitGTK from one
batch page per engine, voted into the goldens the UI-Q9 grid engine is tested
against. The goldens and their schema live with the engine, in
[`ui-q9-iter/fixtures/oracle/`](../../../ui-authoring/experiments/ui-q9-iter/fixtures/oracle/SCHEMA.md).

- **`tool/`** — the D oracle (`css-grid-oracle`), a dub package.
- **`*.py`, `mb.sh`, `font.html`, `results/`** — round 1's throwaway Python
  prototype, kept as evidence ([below](#the-python-prototype-evidence)). The
  D tool reproduces its results (see [Acceptance](#acceptance-against-the-python-run)).

## The D oracle

| module                     | what                                                                                                                                       |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `source/oracle/fixture.d`  | The fixture tree; an HTML subset parser (character references, HTML's eof-in-tag rule), the HTML renderer, the tree's JSON                 |
| `source/oracle/page.d`     | The batch page: the calibration probe first, then every fixture in its own `srcdoc` iframe, `K` in flight; each one measured twice (below) |
| `source/oracle/harness.d`  | The localhost server (one per engine), the three launchers (`setsid`, killed as a process group), version stamping, the calibration check  |
| `source/oracle/vote.d`     | Edge rounding and the vote: agreed, majority with the dissenter, disputed; medians, `exact`, approved overrides                            |
| `source/oracle/golden.d`   | Shards, corpus files, raw runs, the drift report                                                                                           |
| `source/oracle/features.d` | Feature tags, and the `outOfScope` labels (`dejavu-text`, `inline-box`, `multicol`, `table`, …)                                            |
| `source/oracle/taffy.d`    | Taffy's corpus and its exclusions; the Python run's `describeElement` output as raw runs                                                   |
| `source/oracle/jsonout.d`  | Canonical JSON: sorted keys, ASCII, six decimals at most                                                                                   |
| `source/oracle/tier.d`     | The fractional-font tier: font sizes and line-heights resolved statically from the tree, the per-size probe check                          |
| `source/oracle/utopia.d`   | The utopia.fyi demo fixture, its text as em-sized `inline-block` atoms                                                                     |

Commands (`css-grid-oracle <command> --help` lists the options):

| command           | does                                                                                                  |
| ----------------- | ----------------------------------------------------------------------------------------------------- |
| `corpus-taffy`    | Taffy's `test_fixtures/grid/` → a corpus file                                                         |
| `run`             | lays a corpus (a corpus file, or goldens) out in the engines, in parallel → one raw run per engine    |
| `vote`            | raw runs → goldens, printing the counts and the drift from the goldens it replaces                    |
| `regen`           | `run`, then `vote`                                                                                    |
| `compare-runs`    | two runs of one engine, fixture by fixture (unrounded boxes and rounded edges)                        |
| `page`            | a corpus → its batch page, to open in a browser by hand                                               |
| `edges`           | one engine's rounded edges of one golden fixture: the `edges` of a proposed override                  |
| `import-describe` | the Python run's `describeElement` JSON → a raw run                                                   |
| `inventory`       | a suite's pages, and why any is not harvested                                                         |
| `harvest`         | a suite → checked fixtures → goldens (below)                                                          |
| `propose-wpt`     | proposed overrides for disputed fixtures whose WPT assertions pass in one engine only                 |
| `fuzz`            | generate, vote, shrink, and add the shrunk cases to a corpus (below)                                  |
| `revote`          | re-votes goldens from the votes they hold, without an engine: after an override, vote or label change |
| `utopia`          | writes the utopia.fyi demo fixture (text as em-sized atoms) at 19 widths                              |

### Regenerating

Everything runs from the opt-in `ui-research` dev shell, which carries the
three engines (the dev shell's Chromium as `$CHROME_BIN`, Firefox,
`MiniBrowser` as `$MINIBROWSER`, `xvfb-run`) and Taffy at `497de49c` as
`$SPARKLES_FLAKE_INPUT_TAFFY_SRC`. No CI job enters it, and the oracle is
never part of `ci test`. From the repository root:

```bash
nix develop .#ui-research -c bash -c '
  cd docs/research/ui-layout/experiments/css-grid-oracle/tool && dub build -b checked &&
  O=../../../../ui-authoring/experiments/ui-q9-iter/fixtures/oracle &&
  ./build/css-grid-oracle corpus-taffy --taffy "$SPARKLES_FLAKE_INPUT_TAFFY_SRC" --out /tmp/taffy-grid.jsonl &&
  ./build/css-grid-oracle regen --corpus /tmp/taffy-grid.jsonl --name taffy-grid \
      --out $O/taffy-grid --overrides $O/spec-overrides.jsonl'
```

The harvested corpora come from the shell's sparse, hash-pinned WPT
(`$SPARKLES_WPT_CSS_GRID`) and Ladybird (`$SPARKLES_LADYBIRD_GRID_TESTS`)
checkouts, and the review corpus from `../review/`:

```bash
B=./build/css-grid-oracle; S="--overrides $O/spec-overrides.jsonl"
$B corpus-taffy --path ../../../../ui-authoring/experiments/ui-q9-iter/fixtures/review --name review --out /tmp/review.jsonl
$B regen --corpus /tmp/review.jsonl --name review --out $O/review $S
export CSS_GRID_ORACLE_SERIAL=1   # one engine at a time on a shared host
$B harvest --name wpt-check-layout --kind checkLayout --skip /subgrid/ --out $O/wpt-check-layout $S
$B harvest --name wpt-subgrid --only /subgrid/ --out $O/wpt-subgrid $S
$B harvest --name ladybird-subgrid --suite ladybird --only subgrid --out $O/ladybird-subgrid $S
```

A corpus that is not generated from a pinned input (the fuzzer's shrunk
cases, the hand-written subgrid seeds) is regenerated from its own goldens:
`--corpus $O/<corpus>`. `regen` prints the drift before it overwrites: the
engine versions that moved, and every fixture whose status or golden edges
changed (an `agreed` fixture losing its agreement is flagged `RED FLAG`).

### How a run measures

1. **Calibration first.** The page lays out a 10 px box and Ahem `HHHH` in a
   fixture-like iframe and `POST`s them; the harness aborts the engine's run
   unless they are 10 and 40 px at a device-pixel ratio of 1 (WebKitGTK under
   Xvfb's default DPI fails it: `-dpi 96` is passed).
2. **Each fixture in its own `srcdoc` iframe** (800 × 600), `K` = 16 in
   flight, with Taffy's base stylesheet and the body class `border-box ltr`.
   The root and every descendant element are measured with
   `getBoundingClientRect`, relative to the parent, with the root's computed
   `grid-template-*` (unless it opts out with
   `data-test-resolved-track-lists="false"`, as Taffy's huge-grid fixtures do).
3. **Measured twice.** The page then makes the queries Taffy's
   `describeElement` makes, lays the root out from scratch (`display: none`
   and back), and measures again. The second measurement is the vote; when
   it differs from the first, the vote is marked `unstable` and keeps the
   first as `first`. WebKitGTK 2.54 is unstable on two Taffy fixtures
   (below); Chromium and Firefox never are. The relayout doubles WebKit's
   time.
4. **One `POST`** of every result; the engine's process group is killed.

### Acceptance against the Python run

`compare-runs` over the D harness's runs and the Python run's (imported with
`import-describe`), Taffy's 590 included fixtures:

| engine                            | unrounded boxes equal | rounded edges equal |
| --------------------------------- | --------------------: | ------------------: |
| Chromium 156.0.8078.47            |             590 / 590 |           590 / 590 |
| Firefox 158.0.1 (Python: 150.0.1) |             590 / 590 |           590 / 590 |
| WebKitGTK 2.54.1                  |             588 / 590 |           588 / 590 |

The two WebKit differences are its unstable fixtures. WebKitGTK's layout of
`chrome_issue_325928327` (an `aspect-ratio` child with a percentage height in
a `width: 100%` grid) and `grid_max_content_single_item_margin_percent`
(percentage margins on a spanning item) depends on the layouts before it: the
Python run, the D run's first measurement and its from-scratch relayout give
three different answers for the second (55.58, 52 and 40 px for the middle
column), while the relayout matches Chromium and Firefox there. Run alone,
the first fixture comes out differently again. Everything else is
deterministic: three runs of WebKit at `K` = 16 and one at `K` = 1 are
identical.

### Corpora

| corpus             | source                                                   | fixtures | agreed | majority (dissent)                       | disputed | exact | shards |
| ------------------ | -------------------------------------------------------- | -------: | -----: | ---------------------------------------- | -------: | ----: | -----: |
| `taffy-grid`       | Taffy `497de49c` `test_fixtures/grid/`                   |      590 |    537 | 50 (Firefox 34, WebKit 16)               |        3 |   564 |      5 |
| `review`           | round 1's reviewer fixtures (`../review/`)               |       46 |     43 | 3 (Firefox 2, WebKit 1)                  |        0 |    43 |      1 |
| `wpt-check-layout` | WPT `5b995ec7` `css/css-grid/`, `checkLayout` pages      |    3,503 |  3,345 | 100 (Firefox 41, Chromium 33, WebKit 26) |       58 | 3,224 |     48 |
| `wpt-subgrid`      | WPT `css/css-grid/subgrid/`, every kind of test          |      340 |    311 | 25 (WebKit 11, Firefox 9, Chromium 5)    |        4 |   264 |      7 |
| `ladybird-subgrid` | Ladybird `4c574ef9` grid inputs named `*subgrid*`        |       35 |     13 | 20 (Firefox 20)                          |        2 |    31 |      1 |
| `fuzz`             | `fuzz --seed 1000`, shrunk                               |        5 |      0 | 3 (Firefox 2, Chromium 1)                |        2 |     3 |      1 |
| `engine-utopia`    | `utopia` (the utopia.fyi demo, text as atoms), 19 widths |       19 |     15 | 4 (Firefox 4)                            |        0 |     0 |      4 |

Engines: Chromium 156.0.8078.47, Firefox 158.0.1, WebKitGTK 2.54.1, the
`ui-research` shell's. Across the corpora the goldens carry, by feature tag,
1,433 vertical-writing-mode fixtures, 883 `rtl`, 735 `abspos`, 1,518
`margin`, 617 `min-max-size`, 392 `named-lines`, 40 `span-name`, 257
`baseline` and 96 `last-baseline`, 379 `subgrid`, 69 `aspect-ratio`, 58
`percent-padding`, 25 `percent-gap` and 27 `overflow-scroll`.

- **How the harvested corpora are made** (`harvest`, `wpt.d`): each engine
  loads every page from a localhost copy of the suite, in an 800 × 600
  iframe without scrollbars (their width differs by engine) and with
  generated content turned off (a fixture tree has no generated content;
  WPT's line-name tests label items with counters). Each root (the elements
  a `checkLayout` call names, else the outermost grids; a grid or flex item
  is replaced by its container) becomes a fixture tree: the cascade resolved
  to longhands, the root's inherited properties, a viewport of its parent's
  size and writing mode. Rules for other pseudo-elements (`::first-letter`,
  `::first-line`, `::marker`, …), which no element matches, are kept apart
  as the element's `pseudo` and rendered as a `<style>`; until 2026-11-30
  they were silently dropped (below). The trees, laid out as fixtures in all three
  engines, are kept only where the layout is the page's in every engine.
  WPT's own `data-expected-*` checks are recorded per engine (`wpt` field).
  Ladybird's inputs use the platform fonts, so the harvest forces Ahem on
  every element of those pages first.
- **Disputed fixtures and overrides** (`oracle/spec-overrides.jsonl`): the 3
  Taffy ones, worked from css-grid-2 §11.5 and css-position-3 and all
  following Chromium, were **approved** by the owner on 2026-11-30 (re-derived
  first: every edge stands); they gate within 1 px, as the Chromium layouts
  they follow are fractional. Of the 2 review ones from round 1,
  `codex_subgrid_empty_edge_padding` (the spec example's 90 px against the
  Chromium/Firefox 60 px) is **rejected**: the majority golden stands, and
  `agy_many_fr_total` stays proposed (the majority already equals it); the
  rest are `proposed`; 9 WPT ones proposed
  mechanically by `propose-wpt`, where the page's own assertions pass in one
  engine only. The other 55 disputed WPT and Ladybird fixtures (most of them
  baseline alignment: multicol, line-clamp, flex and overflow cases) have no
  proposal yet: every engine passes their WPT assertions, which do not
  cover the boxes the engines disagree on.
- **Against the Python run** (Taffy, Firefox 150), the D harness's vote moves
  two fixtures: `chrome_issue_325928327` from agreed to a WebKit dissent
  (its unstable relayout), and
  `grid_max_content_single_item_margin_percent` from a WebKit dissent to
  agreed. Agreeing within 1 px off the pixel grid turned one more Firefox
  dissent into agreement.

### Scope labels and the fractional-font tier

Both are decided from the fixture tree alone and documented in `SCHEMA.md`.

- **`outOfScope`**: a fixture that needs what the engine does not lay out
  yet carries a label per need, for the engine to report as "out of scope:
  <label>" instead of a skip. Lines of atoms and Ahem text, `<br>`, a
  floated root and `line-clamp` over such lines are in scope; non-Ahem text
  in lines (`dejavu-text`, `dejavu-metrics`, `monospace-text`), inline boxes
  (`inline-box`, `block-in-inline`), `text-indent`, `vertical-align` other
  than baseline, real floats, multicol, tables, `-webkit-box`, sticky and
  pseudo-element rules are not (`SCHEMA.md` defines each).
  `wpt-check-layout`: 85 of 3,503 out of scope (`pseudo-element` 24, table
  20, multicol 18, `dejavu-text` 13, `dejavu-metrics` 10, sticky 6,
  `inline-box` 4, `block-in-inline` 4); `wpt-subgrid`: 1 of 340
  (`text-indent`); the other corpora none. Excluded records name
  `replaced`, `form-control` or `table` where their reason does.
- **The fractional-font tier**: a fixture where some element resolves to a
  fractional font size or line-height. Only engines whose calibration probe
  is exact (within 1/64 px per advance) at every size the fixture uses vote;
  the golden is the per-edge median of three voters, or of a pair within
  1 px of each other (the engine must then be within 1 px of each), and the
  voters' line counts must match. No fixture of the six harvested and Taffy
  corpora enters it (every font size and line-height there is whole). The
  utopia.fyi demo does, at every width:

  | the demo at 19 widths                      | agreed | majority     | disputed |
  | ------------------------------------------ | -----: | ------------ | -------: |
  | glyph text (part B's), plain vote          |      0 | 3 (WebKit)   |       16 |
  | glyph text, the tier                       |      0 | 7 (WebKit 7) |       12 |
  | em-sized atoms (`engine-utopia`), the tier |     15 | 4 (Firefox)  |        0 |

  Under the tier the glyph text loses WebKitGTK everywhere (it snaps Ahem's
  advances to whole pixels: 13 px at 12.5 px) and Chromium at the sizes
  where its advances drift by more than 1/64 px (10.766 at 10.790); where
  Firefox votes alone the fixture is disputed. The atom form lays out no
  glyph: every word is an empty `n`em × 1em `inline-block`, its baseline
  0.2em up as Ahem's, a word space a 1em right margin, and the break the
  wrap opportunity between adjacent atoms (U+200B there made Blink and
  WebKit open a line holding only the U+200B after an overflowing word, and
  Gecko not). All three engines pass the probe; Firefox, whose font sizes
  and line-heights are kept in 1/60 px, is more than 1 px from the median
  at 4 widths (1–2 px).

The demo is generated, then voted like any corpus:

```bash
$B utopia --out ../fixtures/engine-utopia
$B corpus-taffy --taffy x --path ../fixtures/engine-utopia --name engine-utopia --out /tmp/utopia.jsonl
$B regen --corpus /tmp/utopia.jsonl --name engine-utopia --out $O/engine-utopia $S
```

`revote --golden $O/<corpus> $S` re-votes a corpus from the votes its
goldens hold, without an engine (after an override or a labelling change).
It reproduces every record byte for byte except the fractional-font tier's
`expected.tier` (recomputed from votes kept to six decimals, its last digit
can move), so `engine-utopia` is regenerated with `regen`, not re-voted.
`revote --splice <goldens>` first replaces a corpus's fixtures of the pages
another harvest holds (`harvest --only <path> --only …`, repeatable): a fix
to the harvest re-records only the pages it touches.

**The pseudo-element fix.** The harvest matched each rule's selector
against the element, which a pseudo-element selector never matches, so
`::first-letter` and `::first-line` rules vanished:
`grid-container-ignores-first-letter-001#6` and `#10` were the same
fixture of plain text. WPT's `css/css-grid/` at `5b995ec7` has such rules
in 4 `checkLayout` pages (`grid-container-ignores-first-letter-001`,
`-first-line-001`, `grid-item-accepts-first-letter-001`, `-first-line-001`)
and none in a harvested subgrid or Ladybird page beyond `::before`
counters, which stay off. Those 4 pages were re-harvested and spliced in:
their 20 fixtures kept their votes and goldens, now with the rules in their
`html` (`#6` and `#10` differ), and `grid-item-accepts-first-letter-001` and
`-first-line-001` (#1, #2 each), excluded before because their fixture lacked
the rules, now lay out as their page and joined the corpus (all agreed). A
root's parent's rules are kept too, on the viewport (`.viewport::first-line`).
`grid-container-ignores-first-line-001#6`, `#8`, `#10` and `#12` stay
excluded: in Firefox the page's `inline-grid` lines are 200 px tall (the
container's `::first-line` `line-height`) and the fixture's 20 px; the fixture writes the root's inherited `line-height: 20px` on the
root, which is the likely difference.

### Excluded fixtures

Every corpus's `excluded.jsonl` lists each excluded fixture with its reason.

| corpus             | excluded | why                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| ------------------ | -------: | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `taffy-grid`       |    3 + 2 | Taffy's 3 `x`-prefixed fixtures are disabled upstream. `grid_overlarge_auto_repeat_track_list_over_u16` and `grid_overlarge_auto_repeat_fixed_plus_large_track_list` build an 84 KB `repeat(auto-fill, 1px × 21000)` track list in a `<script>` to probe the UA's track limit, which css-grid-2 ("Limiting Large Grids") leaves UA-defined. Written as an inline style (the only form a fixture tree has for a style a script set), Firefox 158 does not finish laying it out in 280 s and Chromium 156 drops the declaration (89,990 px where the script gives 8,999), so it has no engine-independent fixture form |
| `wpt-check-layout` |      145 | 51 whose fixture does not lay out as the page in some engine (the difference is the reason: mostly a container whose own parent's layout the viewport does not carry); 50 with replaced, form or table elements (`img`, `canvas`, `input`, `table`), outside the fixture model; 41 whose script changes the page after it loads; 2 stylesheets that were not readable when the page was harvested; `grid-item-auto-repeat-large-gap`, which Firefox never finishes (the same UA-defined limit as Taffy's two)                                                                                                        |
| `wpt-subgrid`      |      107 | 79 that do not lay out as their page (most: subgrids nested in blocks or tables the viewport does not reproduce); 16 dynamic pages; 9 with replaced elements; 3 pages with no grid container outside a reference                                                                                                                                                                                                                                                                                                                                                                                                     |
| `ladybird-subgrid` |        1 | a replaced element                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |

Not harvested at all: WPT's references, crash, parsing, animation and
masonry (`grid-lanes/`) tests, and its mismatch reftests.

### Timings

On pc2-local (32 cores). Taffy's 590 fixtures, the three engines in
parallel:

| engine         | in-page | wall, incl. start-up |
| -------------- | ------: | -------------------: |
| Chromium 156   |   1.9 s |                2.1 s |
| Firefox 158    |   2.0 s |                2.7 s |
| WebKitGTK 2.54 |  26.4 s |               30.9 s |

`regen` (three runs, the vote, the shards): 31 s of wall time, WebKit's.
Without the second measurement WebKit's in-page time is 12.4 s.

The harvests, one engine at a time (`CSS_GRID_ORACLE_SERIAL=1`, which a
shared host needs): `wpt-check-layout` 65 s for 433 pages and 3,554 laid-out
fixtures (the harvest itself 7–18 s per engine; the fixture runs 11–13 s);
`wpt-subgrid` 20 s; `ladybird-subgrid` 14 s. `engine-utopia` (19 fixtures, 75 probed
font sizes): 0.6–4.9 s of wall time per engine, WebKit's the longest.

### Fuzzing

`fuzz` (`gen.d`, `fuzz.d`) is the research's §5.7 loop, run on demand (never
in `ci test`):

1. A seeded generator writes fixtures in Taffy's setting, weighted towards
   spanning items over intrinsic and flexible tracks, fr below 1,
   `fit-content()`, auto-fill/auto-fit, dense packing, baselines, and
   subgrids with gaps, line names, padding and nesting.
2. The three engines vote on every fixture (Taffy in process was left out:
   it needs a Rust build and a C ABI the repository does not have, and the
   browsers are fast enough to vote on every generated case).
3. An interesting case — `--target disagree`, the engines do not all agree;
   or `--target engine --engine-cmd CMD`, an engine under test (a program
   that reads a corpus file and writes a raw run) misses a golden that is
   agreed or held by a majority — is shrunk by delta debugging: drop an
   element, a declaration or a text run, drop a track, unwrap `minmax()`,
   `fit-content()` or `repeat()`, halve a length, shorten a word. Every step
   is one batch of all candidates through the three engines, and the first
   candidate with the same status and dissenters wins. The root keeps
   `display: grid`.
4. `--write DIR` adds the shrunk cases to a corpus and re-votes it.

The first run (`--seed 1000 --count 300 --max-shrink 5 --max-rounds 30`,
one engine at a time, 14 min): 208 agreed, 70 majority, 22 disputed; the
first five interesting cases, shrunk from 9–16 nodes to 2–3, are the `fuzz`
corpus: an auto-fit grid with a `last baseline` item (disputed), a
`0.25fr` nested grid (Firefox dissents), an `aspect-ratio` box with a
`medium` border (disputed), an empty subgrid with `overflow: hidden` and a
width (Firefox), and an `aspect-ratio` item in a subgrid of a 10 px grid
(Chromium).

```bash
CSS_GRID_ORACLE_SERIAL=1 ./build/css-grid-oracle fuzz --seed 1000 --count 300 --max-shrink 5 \
    --write $O/fuzz --name fuzz $S
```

## The Python prototype (evidence)

> [!WARNING]
> **Throwaway Python, kept as evidence.** The repository writes scripts in D
> (see AGENTS.md, "Scripts are D"); the D tool above replaces these scripts.
> They are what produced the research page's numbers, and should not be
> extended.
>
> | file                                         | what                                                                                                                                                                   |
> | -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
> | `build_iframes.py`                           | Writes the batch page: every active Taffy grid fixture in its own `srcdoc` iframe with Taffy's base CSS and `test_helper.js`, 16 in flight; one `POST` of all results. |
> | `build_batch.py`                             | The first, abandoned variant: every fixture in one document. Firefox is quadratic there, and a malformed fixture swallows its neighbours (page §3).                    |
> | `run_batch.py`                               | Serves a page on localhost, starts one headless engine with a temporary profile, and writes the `POST`ed JSON.                                                         |
> | `mb.sh`                                      | Starts WebKitGTK's `MiniBrowser` on X11 (`run_batch.py` runs it under `xvfb-run -dpi 96`).                                                                             |
> | `compare.py`                                 | Pairwise and three-engine agreement on every rounded box, against Taffy's XML goldens too.                                                                             |
> | `font.html`                                  | The calibration probe: Ahem `HHHH` must be 40 px and a 10 px box 10 px (the Ahem face is Taffy's, base64-encoded).                                                     |
> | `results/{chromium,firefox,webkit}.json.zst` | Each engine's output for the 592 fixtures (zstd; 2.5 MB each unpacked).                                                                                                |
> | `results/compare.txt`                        | `compare.py` over those three: the page's agreement numbers.                                                                                                           |
> | `results/font-{chromium,webkit}.json`        | The calibration probe's output.                                                                                                                                        |

Edits since the run: the Taffy checkout, the browsers and the `mb.sh` path are
read from `$TAFFY`, `$CHROMIUM`, `$FIREFOX`, `$XVFB_RUN` and `$MINIBROWSER`,
each defaulting to what the run used. Not kept: the one-document batch page
and its outputs, and the intermediate 20-fixture probes.

### Re-running the prototype

The opt-in `ui-research` dev shell carries everything but Python 3.12+ (the
dev shell's own Python is 3.11): Taffy at `497de49c` as
`$SPARKLES_FLAKE_INPUT_TAFFY_SRC`, the dev shell's Chromium as `$CHROME_BIN`,
Firefox, `xvfb-run`, and `MiniBrowser` as `$MINIBROWSER`. From the repository
root:

```bash
PY=$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#python3)/bin/python3
nix develop .#ui-research -c bash -c "
  cd docs/research/ui-layout/experiments/css-grid-oracle &&
  export TAFFY=\$SPARKLES_FLAKE_INPUT_TAFFY_SRC CHROMIUM=\$CHROME_BIN &&
  $PY -I build_iframes.py /tmp/ifr.html &&
  for e in chromium firefox webkit; do $PY -I run_batch.py /tmp/ifr.html \$e /tmp/\$e.json; done &&
  $PY -I compare.py /tmp"
```

To compare the committed results instead, unpack them
(`zstd -d results/*.zst --output-dir-flat /tmp`) and run `compare.py /tmp`.

Re-run on 2026-11-28 from the repository: `compare.py` prints
`results/compare.txt` exactly. Chromium 156.0.8078.47 and WebKitGTK 2.54.1
are the repository's nixpkgs builds, the same store paths the run used, and
their output matches the committed results apart from the timing field. The
shell's Firefox is 158.0.1, where the run used 150.0.1 from a user profile:
every box is the same, and 18 `grid_overlarge_*` fixtures serialise a clamped
grid-line value differently (−30000 where 150 gave −10000).
