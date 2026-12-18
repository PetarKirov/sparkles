#!/usr/bin/env bash
# Runs the canvas baseline on Mesa 26.2.5 from the repository's pinned nixpkgs.
# Usage: ./run.sh radv|lvp   (the hosts' system Mesa is older; see ../README.md)
set -euo pipefail
cd "$(dirname "$0")"
driver=${1:-radv}
case "$driver" in
radv) icd=radeon_icd ;;
lvp) icd=lvp_icd ;;
*) echo "usage: $0 radv|lvp" >&2; exit 2 ;;
esac
mesa=$(nix build --no-link --print-out-paths --inputs-from ../../../../.. nixpkgs#mesa | head -1)
export VK_DRIVER_FILES="$mesa/share/vulkan/icd.d/$icd.x86_64.json"
dub build --compiler=ldc2 -b bench-exe -q
./build/rhi-p1-canvas-baseline
