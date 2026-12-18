#!/usr/bin/env bash
# Phase 4's validation run: the RHI painter (and, as the control, the
# canvas's replay) under VK_LAYER_KHRONOS_validation with synchronization
# validation and GPU-assisted validation, as P1 ran it. Never time with it.
#   ./validate.sh radv|lvp [NAME…] > results/validation-DRIVER.txt
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
source "$here/../mesa.sh"
case "${1:-}" in
    radv) VK_DRIVER_FILES=$(rhi_icd radv); export VK_DRIVER_FILES; out=out-radv ;;
    lvp) VK_DRIVER_FILES=$(rhi_icd lvp); export VK_DRIVER_FILES; out=out ;;
    *) echo "usage: $0 radv|lvp [NAME…]" >&2; exit 2 ;;
esac
shift
export SPARKLES_FONTS_PATH=$(nix build --no-link --print-out-paths "git+file://$repo?rev=$(git -C "$repo" rev-parse HEAD)#sparkles-fonts" 2>/dev/null)/fonts
export VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation
export VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1
export VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1
export VK_KHRONOS_VALIDATION_REPORT_FLAGS=error,warn,perf
export VK_KHRONOS_VALIDATION_DEBUG_ACTION=VK_DBG_LAYER_ACTION_LOG_MSG
names=("$@")
[ ${#names[@]} -gt 0 ] || names=($(cd "$here/recordings" && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'))
for name in "${names[@]}"; do
    echo "## $name: RHI painter"
    "$here/build/p2-painter" "$here/$out/$name.p2l" --reference "$here/$out/$name" --name "$name" 2>&1 \
        | grep -v ': 100.0000% exact' || true
    echo "## $name: canvas replay (control)"
    P2_VALIDATE=1 "$here/build/p2-replay" "$here/recordings/$name.spkrec.gz" 2>&1 | grep -v '^frame' || true
done
