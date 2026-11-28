#!/usr/bin/env bash
# Runs a command in the repository's own dev shell, inside this directory.
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" && exec nix develop -c bash -c "cd docs/research/ui-authoring/experiments/ui-q9-iter && $*"
