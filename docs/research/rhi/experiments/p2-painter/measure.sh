#!/usr/bin/env bash
# Phase 4: per frame, the median of N draws (after one that uploads), today's
# canvas replaying the recording (`p2-replay --time`) and the RHI painter
# drawing its lowered frames (`p2-painter --time`), on RADV and lavapipe.
# Build both with -b bench-exe first; run ./oracle.sh for each driver first
# (P2_OUT=out-radv for RADV), which writes the lowered frames.
#   ./measure.sh [N] [ROUNDS] -> results/time-{radv,lvp}-{canvas,rhi}-rK.txt
# Rounds alternate the drivers and the two programs, so load drifts hit both.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
n=${1:-15}
rounds=${2:-5}
source "$here/../mesa.sh"
export SPARKLES_FONTS_PATH=$(nix build --no-link --print-out-paths "git+file://$repo?rev=$(git -C "$repo" rev-parse HEAD)#sparkles-fonts" 2>/dev/null)/fonts
names=($(cd "$here/recordings" && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'))
for round in $(seq 1 "$rounds"); do
for driver in radv lvp; do
    icd=$driver; out=out-radv
    [ "$driver" = lvp ] && { icd=lvp; out=out; }
    [ "$driver" = radv ] && icd=radeon
    VK_DRIVER_FILES=$(rhi_icd "$icd"); export VK_DRIVER_FILES
    canvas=$here/results/time-$driver-canvas-r$round.txt
    rhi=$here/results/time-$driver-rhi-r$round.txt
    : > "$canvas"
    : > "$rhi"
    for name in "${names[@]}"; do
        echo "## $name" >> "$canvas"
        "$here/build/p2-replay" "$here/recordings/$name.spkrec.gz" --time "$n" 2>&1 | grep -v WARNING >> "$canvas"
        "$here/build/p2-painter" "$here/$out/$name.p2l" --time "$n" --name "$name" 2>&1 | grep -v WARNING >> "$rhi"
    done
done
done
