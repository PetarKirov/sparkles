#!/usr/bin/env bash
# Runs a command in the repository's own dev shell, inside this directory:
#   ./run.sh 'dub build -c q9-grid --compiler=ldc2 --skip-registry=all'
#   ./run.sh './build/proto-viewer --page dashboard'
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" && exec nix develop -c bash -c "cd docs/research/ui-authoring/experiments/proto-viewer && $*"
