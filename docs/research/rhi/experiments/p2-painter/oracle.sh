#!/usr/bin/env bash
# Phase 1's oracle: each recording replayed through today's VulkanCanvas
# (lavapipe), every frame read back to out/NAME/fNNN.png and lowered to
# out/NAME.p2l, the frames compared with the application's own shot.
#   ./oracle.sh [NAME…]  > results/oracle-lvp.txt
#   P2_ICD=radeon P2_OUT=out-radv ./oracle.sh  # the same on RADV (its shots are
#                                               lavapipe's, so only the replay matters)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
source "$here/../mesa.sh"
VK_DRIVER_FILES=$(rhi_icd "${P2_ICD:-lvp}"); export VK_DRIVER_FILES
export SPARKLES_FONTS_PATH=$(nix build --no-link --print-out-paths "git+file://$repo?rev=$(git -C "$repo" rev-parse HEAD)#sparkles-fonts" 2>/dev/null)/fonts
names=("$@")
[ ${#names[@]} -gt 0 ] || names=($(cd "$here/recordings" && ls *.spkrec.gz | sed 's/\.spkrec\.gz$//'))
mkdir -p "$here/${P2_OUT:-out}"
# The shots are lavapipe's: compared only there.
ref=
[ "${P2_ICD:-lvp}" = lvp ] && ref=1
for name in "${names[@]}"; do
    echo "== $name"
    "$here/build/p2-replay" "$here/recordings/$name.spkrec.gz" --out "$here/${P2_OUT:-out}/$name" \
        --lowered "$here/${P2_OUT:-out}/$name.p2l" \
        $([ -n "$ref" ] && [ -e "$here/shots/$name.png" ] && echo --reference "$here/shots/$name.png") \
        | grep -v '^frame' | sed "s|$here/||g"
done
