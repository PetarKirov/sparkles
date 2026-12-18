#!/usr/bin/env bash
# Phases 2-3: every lowered recording (from ./oracle.sh) drawn by the RHI
# painter and compared with the canvas's drawing of it on the same driver.
#   ./paint.sh            > results/painter-lvp.txt    (lavapipe, against out/)
#   P2_ICD=radeon P2_OUT=out-radv ./paint.sh > results/painter-radv.txt
#   P2_TIME=15 ./paint.sh  timing instead: medians of 15 draws per frame
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/../mesa.sh"
VK_DRIVER_FILES=$(rhi_icd "${P2_ICD:-lvp}"); export VK_DRIVER_FILES
ref=${P2_OUT:-out}
names=("$@")
[ ${#names[@]} -gt 0 ] || names=($(cd "$here/recordings" && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'))
for name in "${names[@]}"; do
    if [ -n "${P2_TIME:-}" ]; then
        "$here/build/p2-painter" "$here/$ref/$name.p2l" --time "$P2_TIME" --name "$name"
    else
        "$here/build/p2-painter" "$here/$ref/$name.p2l" --reference "$here/$ref/$name" \
            --out "$here/$ref-rhi/$name" --name "$name" | grep -v ': 100.0000% exact' || true
        echo "($name: every other frame exact)"
    fi
done
