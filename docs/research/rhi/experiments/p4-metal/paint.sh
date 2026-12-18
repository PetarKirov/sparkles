#!/usr/bin/env bash
# P4: P2's painter on the Metal backend, against P2's recordings, on macOS.
#
#   ./paint.sh oracle [NAME…]   each recording replayed through today's VulkanCanvas
#                               on MoltenVK (the dev shell's Vulkan driver, on the same
#                               Apple GPU): reference PNGs → ../p2-painter/out-mvk/NAME/,
#                               lowered frames → out-mvk/NAME.p2l
#   ./paint.sh paint [NAME…]    the lowered frames drawn by the RHI painter on Metal 4
#                               and compared with out-mvk/ (P2_OUT=out-lvp: with the
#                               lavapipe references and lowered frames made on Linux)
#   P2_TIME=15 ./paint.sh paint timing instead: medians of 15 draws per frame
#   ./paint.sh time [N] [ROUNDS]  P2's measure.sh on this Mac: per frame, the median of N
#                               draws, today's canvas on MoltenVK (`p2-replay --time`)
#                               against the RHI painter on Metal (`p2-painter --time`),
#                               rounds alternating the two → results/time-m4max-{canvas,rhi}-rK.txt;
#                               fold them with ../p2-painter/summarize.d results/time-m4max
#
# The recordings name their font blobs. The macOS build of this checkout's
# `sparkles-fonts` is not byte-identical to the Linux one the recordings were
# made with, so $P4_FONTS must hold the Linux bundle (`nix build
# .#sparkles-fonts` on x86_64-linux, copied over).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
p2=$here/../p2-painter
fonts=${P4_FONTS:-$HOME/code/tmp/rhi-p4/fonts-linux}
what=${1:-paint}
shift || true
names=("$@")
[ ${#names[@]} -gt 0 ] || names=($(cd "$p2/recordings" && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'))
ref=${P2_OUT:-out-mvk}
dev() { nix develop "$repo" -c bash -c "$1"; }
cd "$p2"
case "$what" in
oracle)
    [ -x build/p2-replay ] || dev "SPARKLES_DUB_PASSTHROUGH=1 dub build -c replay -b bench-exe --compiler=ldc2 --skip-registry=all -q"
    mkdir -p "$ref"
    for name in "${names[@]}"; do
        echo "== $name"
        dev "SPARKLES_FONTS_PATH=$fonts ./build/p2-replay recordings/$name.spkrec.gz --out $ref/$name --lowered $ref/$name.p2l" \
            | grep -v '^frame'
    done ;;
paint)
    [ -x build/p2-painter ] || dev "SPARKLES_DUB_PASSTHROUGH=1 dub build -c painter -b bench-exe --compiler=ldc2 --skip-registry=all -q"
    for name in "${names[@]}"; do
        if [ -n "${P2_TIME:-}" ]; then
            ./build/p2-painter "$ref/$name.p2l" --time "$P2_TIME" --name "$name"
        else
            ./build/p2-painter "$ref/$name.p2l" --reference "$ref/$name" --out "$ref-rhi/$name" --name "$name"
        fi
    done ;;
time)
    n=${names[0]:-15}
    rounds=${names[1]:-5}
    names=($(cd recordings && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'))
    for round in $(seq 1 "$rounds"); do
        canvas=$here/results/time-m4max-canvas-r$round.txt
        rhi=$here/results/time-m4max-rhi-r$round.txt
        : > "$canvas"
        : > "$rhi"
        for name in "${names[@]}"; do
            echo "## $name" >> "$canvas"
            dev "SPARKLES_FONTS_PATH=$fonts ./build/p2-replay recordings/$name.spkrec.gz --time $n" 2>&1 | grep -v WARNING >> "$canvas"
            ./build/p2-painter "out-mvk/$name.p2l" --time "$n" --name "$name" 2>&1 >> "$rhi"
        done
    done ;;
*) echo "usage: $0 <oracle|paint|time> [NAME…]" >&2; exit 2 ;;
esac
