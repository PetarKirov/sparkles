# CSS Grid oracle prototype (throwaway)

The prototype behind [A CSS Grid oracle](../../css-grid-oracle.md): lay out
Taffy's 592 grid fixtures in Chromium, Firefox and WebKitGTK from one batch page
per engine, and compare the three with each other and with Taffy's
Chrome-generated goldens.

> [!WARNING]
> **Throwaway Python, kept as evidence.** The repository writes scripts in D
> (see AGENTS.md, "Scripts are D"); the harness the page recommends is a D
> tool (§5.3 there). These scripts are what produced the page's numbers, not
> repository tooling, and should be rewritten in D rather than extended.

| file                                         | what                                                                                                                                                                   |
| -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `build_iframes.py`                           | Writes the batch page: every active Taffy grid fixture in its own `srcdoc` iframe with Taffy's base CSS and `test_helper.js`, 16 in flight; one `POST` of all results. |
| `build_batch.py`                             | The first, abandoned variant: every fixture in one document. Firefox is quadratic there, and a malformed fixture swallows its neighbours (page §3).                    |
| `run_batch.py`                               | Serves a page on localhost, starts one headless engine with a temporary profile, and writes the `POST`ed JSON.                                                         |
| `mb.sh`                                      | Starts WebKitGTK's `MiniBrowser` on X11 (`run_batch.py` runs it under `xvfb-run -dpi 96`).                                                                             |
| `compare.py`                                 | Pairwise and three-engine agreement on every rounded box, against Taffy's XML goldens too.                                                                             |
| `font.html`                                  | The calibration probe: Ahem `HHHH` must be 40 px and a 10 px box 10 px (the Ahem face is Taffy's, base64-encoded).                                                     |
| `results/{chromium,firefox,webkit}.json.zst` | Each engine's output for the 592 fixtures (zstd; 2.5 MB each unpacked).                                                                                                |
| `results/compare.txt`                        | `compare.py` over those three: the page's agreement numbers.                                                                                                           |
| `results/font-{chromium,webkit}.json`        | The calibration probe's output.                                                                                                                                        |

Edits since the run: the Taffy checkout, the browsers and the `mb.sh` path are
read from `$TAFFY`, `$CHROMIUM`, `$FIREFOX`, `$XVFB_RUN` and `$MINIBROWSER`,
each defaulting to what the run used. Not kept: the one-document batch page
and its outputs, and the intermediate 20-fixture probes.

## Re-running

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
