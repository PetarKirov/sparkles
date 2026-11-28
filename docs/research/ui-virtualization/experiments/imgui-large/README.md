# Immediate-mode large-view probes

The five headless probes behind
[Immediate-mode large views](../../immediate-mode-large-views.md): per-frame CPU
cost of a 10³–10⁶-entry tree, list and table in egui, Dear ImGui, Clay and
`sparkles:ui`, and the cost of locating the visible range over variable row
heights. Each directory holds one probe's source and the runs that page quotes.

| directory         | probe                        | toolkit, as the page cites it                    | built here by                           |
| ----------------- | ---------------------------- | ------------------------------------------------ | --------------------------------------- |
| `egui-probe/`     | `src/main.rs`, `Cargo.lock`  | egui `90431d9` (0.37.0), a path dependency       | `nix build .#imgui-large-egui-probe`    |
| `imgui-probe/`    | `main.cpp`                   | Dear ImGui `bd4e3b0` (1.93.1 WIP), null backend  | `nix build .#imgui-large-imgui-probe`   |
| `clay-probe/`     | `main.c`                     | Clay `e6cc369` (v0.14)                           | `nix build .#imgui-large-clay-probe`    |
| `extent-probe/`   | `main.cpp`                   | none: prefix sums and a Fenwick tree             | `nix build .#imgui-large-extent-probe`  |
| `sparkles-probe/` | `probe.d`, a dub single file | `sparkles:ui` at `416af591d`; now the repository | `dub build --single probe.d -b checked` |

`results.tsv` in each directory is every run the page quotes;
`sparkles-probe/knee.tsv` and `reflatten.tsv` are the knee sweep and the
explorer's re-flatten cost.

## Building

The toolkits' sources are flake inputs at the revisions above (`egui-src`,
`imgui-src`, `clay-src`); nothing is vendored. The packages in
[`nix/packages/ui-research-probes.nix`](../../../../../nix/packages/ui-research-probes.nix)
build each probe from its committed source with the toolchain the dev shell
uses (GCC, rustc 1.99), with the flags the page records. From the repository
root, build one and run it pinned to a core, as the page's runs were:

```bash
p=$(nix build --no-link --print-out-paths .#imgui-large-imgui-probe)
taskset -c 3 "$p/bin/imgui-probe" tree_clipper 100000   # <scenario> <N> [frames]
nix run .#imgui-large-egui-probe -- rows 100000
nix run .#imgui-large-clay-probe -- windowed 100000
nix run .#imgui-large-extent-probe
```

To edit and rebuild in place, `./run.sh` enters the opt-in `ui-research` shell
(the dev shell plus `$SPARKLES_FLAKE_INPUT_{EGUI,IMGUI,CLAY}_SRC`) here, and
links `egui-probe/egui-src` to the egui checkout first:

```bash
./run.sh 'cd egui-probe && cargo build --release --locked'   # fetches the locked crates from crates.io
./run.sh 'cd imgui-probe && g++ -O2 -g -I"$SPARKLES_FLAKE_INPUT_IMGUI_SRC" main.cpp $SPARKLES_FLAKE_INPUT_IMGUI_SRC/imgui{,_draw,_tables,_widgets}.cpp -o imgui-probe'
./run.sh 'cd clay-probe && gcc -O2 -g -I"$SPARKLES_FLAKE_INPUT_CLAY_SRC" main.c -o clay-probe'
./run.sh 'cd extent-probe && g++ -O2 main.cpp -o extent-probe'
./run.sh 'cd sparkles-probe && dub build --single probe.d -b checked --compiler=ldc2 --skip-registry=all'
```

The `sparkles` probe needs only the default shell
(`nix develop -c bash -c 'cd … && dub build --single probe.d …'`).

## Re-run on 2026-11-28

Every probe builds from the repository (`origin/main` at `013c2fa51`); the
`sparkles` probe builds on LDC and on DMD. A spot check of one scenario each at
`N = 10³`, unpinned, matched `results.tsv` within noise. Two things differ from
the recorded runs:

- The sources are the probes' final versions; some rows of `results.tsv` came
  from earlier ones, so their columns differ (Clay's `last_frame_calls=` became
  `errors=`; the `sparkles` probe later added `p99_us` and `max_us`).
- The `sparkles` probe now builds against the current `sparkles:ui`, not
  `416af591d`: `widget_bytes` is 384 where the runs recorded 328. Check out
  that revision to reproduce the recorded rows exactly.
