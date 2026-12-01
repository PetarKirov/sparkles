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
| `source/oracle/features.d` | Feature tags                                                                                                                               |
| `source/oracle/taffy.d`    | Taffy's corpus and its exclusions; the Python run's `describeElement` output as raw runs                                                   |
| `source/oracle/jsonout.d`  | Canonical JSON: sorted keys, ASCII, six decimals at most                                                                                   |

Commands (`css-grid-oracle <command> --help` lists the options):

| command           | does                                                                                               |
| ----------------- | -------------------------------------------------------------------------------------------------- |
| `corpus-taffy`    | Taffy's `test_fixtures/grid/` → a corpus file                                                      |
| `run`             | lays a corpus (a corpus file, or goldens) out in the engines, in parallel → one raw run per engine |
| `vote`            | raw runs → goldens, printing the counts and the drift from the goldens it replaces                 |
| `regen`           | `run`, then `vote`                                                                                 |
| `compare-runs`    | two runs of one engine, fixture by fixture (unrounded boxes and rounded edges)                     |
| `page`            | a corpus → its batch page, to open in a browser by hand                                            |
| `edges`           | one engine's rounded edges of one golden fixture: the `edges` of a proposed override               |
| `import-describe` | the Python run's `describeElement` JSON → a raw run                                                |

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

| corpus       | fixtures | agreed | majority (dissent)         | disputed | exact | goldens                        |
| ------------ | -------: | -----: | -------------------------- | -------: | ----: | ------------------------------ |
| `taffy-grid` |      590 |    536 | 51 (Firefox 35, WebKit 16) |        3 |   564 | `oracle/taffy-grid/`, 5 shards |

The three disputed Taffy fixtures have overrides proposed from the spec in
`oracle/spec-overrides.jsonl`, waiting for the owner's review; all three
follow Chromium. Against the vote of the Python run (Firefox 150), the D
harness's vote moves two fixtures: `chrome_issue_325928327` from agreed to a
WebKit dissent (its unstable relayout), and
`grid_max_content_single_item_margin_percent` from a WebKit dissent to agreed.

### Excluded fixtures

| fixture                                                                                                    | why                                                                                                                                                                                                                                                                                                                                    |
| ---------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Taffy's 3 `x`-prefixed fixtures                                                                            | disabled upstream                                                                                                                                                                                                                                                                                                                      |
| `grid_overlarge_auto_repeat_track_list_over_u16`, `grid_overlarge_auto_repeat_fixed_plus_large_track_list` | each builds an 84 KB `repeat(auto-fill, 1px × 21000)` track list in a `<script>` to probe the UA's track limit, which css-grid-2 ("Limiting Large Grids") leaves UA-defined. As an inline style Firefox 158 does not finish laying it out in 280 s and Chromium 156 drops the declaration, so it has no engine-independent inline form |

### Timings

On pc2-local (32 cores), the three engines in parallel, Taffy's 590 fixtures:

| engine         | in-page | wall, incl. start-up |
| -------------- | ------: | -------------------: |
| Chromium 156   |   1.9 s |                2.1 s |
| Firefox 158    |   2.0 s |                2.7 s |
| WebKitGTK 2.54 |  26.4 s |               30.9 s |

`regen` (three runs, the vote, the shards): 31 s of wall time, WebKit's.
Without the second measurement WebKit's in-page time is 12.4 s.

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
