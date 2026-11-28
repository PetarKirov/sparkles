#!/usr/bin/env bash
# Runs a command in the repository's opt-in `ui-research` dev shell, inside this
# directory, with egui-probe/egui-src linked to the pinned egui checkout:
#   ./run.sh 'cd clay-probe && cc -O2 -g -I"$SPARKLES_FLAKE_INPUT_CLAY_SRC" main.c -o clay-probe'
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
exec nix develop .#ui-research -c bash -c "cd docs/research/ui-virtualization/experiments/imgui-large && ln -sfn \"\$SPARKLES_FLAKE_INPUT_EGUI_SRC\" egui-probe/egui-src && $*"
