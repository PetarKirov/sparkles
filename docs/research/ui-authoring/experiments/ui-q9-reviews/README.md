# UI-Q9 external reviews: Codex and Antigravity

Two independent reviews of the UI-Q1 … UI-Q9 decisions, the draft
[authoring spec](../../../../specs/ui/authoring.md), and the two UI-Q9
prototypes, [`ui-q9-geometry`](../ui-q9-geometry/README.md) and
[`ui-q9-grid`](../ui-q9-grid/README.md). Both ran on 2026-11-28 against the
prototypes exactly as they are committed beside this directory, each in a
private copy of them.

| file                                      | what                                                                                                                                                                            |
| ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`brief.md`](brief.md)                    | The brief given to Antigravity (`agy`).                                                                                                                                         |
| [`brief-codex.md`](brief-codex.md)        | The brief given to Codex: the same text, worded as a critical rather than an adversarial review.                                                                                |
| [`codex/REVIEW.md`](codex/REVIEW.md)      | Codex's review: 32 ranked findings.                                                                                                                                             |
| `codex/ui-q9-*/src/review_*_oracles.d`    | The regression oracles Codex added: 16 in the grid prototype, 6 in the geometry one. All 22 fail; each failure is a finding.                                                    |
| `codex/probes/`                           | Codex's captured runs (`grid-ldc.txt`, `geometry-ldc.txt`, the three bench logs), and its independent CSS check: `css-grid-oracles.html`, `run_css_oracles.py`, `firefox.json`. |
| [`agy/REVIEW.md`](agy/REVIEW.md)          | Antigravity's review, with its 25 probes.                                                                                                                                       |
| `agy/ui-q9-grid/src/adversarial_probes.d` | The 25 probes. They pass: each asserts the wrong result it found.                                                                                                               |
| `codex/review.patch`, `agy/review.patch`  | The same added files as patches against the prototypes. Neither reviewer changed an existing source file.                                                                       |

Only what the reviewers added is kept; their copies of the prototypes were
otherwise identical to the committed ones (each `run.sh` differed only in the
copy's path). Their session logs are not kept.

## Reproducing a review

Apply the patch from the repository root, run the prototype's tests, and
revert:

```bash
git apply docs/research/ui-authoring/experiments/ui-q9-reviews/codex/review.patch
cd docs/research/ui-authoring/experiments/ui-q9-grid
./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i review'   # 16 failed (codex/probes/grid-ldc.txt)
cd ../ui-q9-geometry
./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i review'   # 6 failed (codex/probes/geometry-ldc.txt)
cd ../../../../.. && git apply -R docs/research/ui-authoring/experiments/ui-q9-reviews/codex/review.patch

git apply docs/research/ui-authoring/experiments/ui-q9-reviews/agy/review.patch
cd docs/research/ui-authoring/experiments/ui-q9-grid
./run.sh 'dub test --compiler=ldc2 --skip-registry=all -- -i probe.'   # 25 passed
cd ../../../../.. && git apply -R docs/research/ui-authoring/experiments/ui-q9-reviews/agy/review.patch
```

Re-run in the repository on 2026-11-28 (`origin/main` at `013c2fa51`), the
whole suite with each patch applied:

| patch   | prototype        | LDC                  | DMD                  |
| ------- | ---------------- | -------------------- | -------------------- |
| `codex` | `ui-q9-grid`     | 67 passed, 16 failed | 67 passed, 16 failed |
| `codex` | `ui-q9-geometry` | 43 passed, 6 failed  | 43 passed, 6 failed  |
| `agy`   | `ui-q9-grid`     | 92 passed            | 92 passed            |

The failing oracles are the same 22 tests that fail in Codex's captured runs.
Antigravity's summary reported 91 tests passing; the file holds 25 probes, and
67 + 25 = 92 pass here.

The CSS fixtures need Firefox, which the dev shell does not carry, and Python.
`run_css_oracles.py` is the reviewer's throwaway recorder, kept as evidence;
it is not repository tooling (scripts are D here). It serves the HTML on
localhost, loads it in a headless Firefox with a temporary profile, and prints
the computed coordinates (`firefox.json` was Firefox 150.0.1):

```bash
nix shell nixpkgs#firefox nixpkgs#python3 -c python3 \
    docs/research/ui-authoring/experiments/ui-q9-reviews/codex/probes/run_css_oracles.py
```

## Reading the reviews

- Line citations in `src/` files hold for the committed prototypes: the
  repository copies keep every source file's line numbering.
- Citations of `NOTES.md` mean each prototype's notes, now its `README.md`;
  Prettier has since reformatted those, so their line numbers have drifted.
  `NOTES-q9.md` and `NOTES-primitives.md` were the grid copy's duplicates of
  the geometry and primitives notes.
- Codex's links to the spec and research pages point at the current pages,
  whose text has moved on from the line each finding cites.
