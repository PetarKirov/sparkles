#!/usr/bin/env bash
# Bootstrap one system's CI tool and development shell (pipeline CIP15).
#
# Every job of a system needs `ci` and the `ci` development shell. This job
# starts with the run and makes sure the required cache holds both before
# those jobs start: when the cache answers for both out paths, it ends
# without substituting anything; otherwise it builds them and
# `with-cache.sh` pushes every derivation as it completes, so no other job
# builds them again.
#
# Shell, not D: it runs before any `ci` exists on the runner, which is the
# point of it (pipeline CPD17).
#
# Usage: ci/bootstrap.sh <system>
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/lib/common.sh"

system=${1:?usage: bootstrap.sh <system>}
cache=$(jq -r '.defaultCaches[0] as $id | .caches[] | select(.id == $id) | .url' "$here/pipeline.json")
# The shell's hash, which keys what ci/devshell-handoff.sh writes for it.
shell_out=$(nix eval --raw --option allow-import-from-derivation false ".#devShells.$system.ci.outPath")
shell_name=${shell_out#/nix/store/}
[ -z "${GITHUB_OUTPUT:-}" ] || printf 'devshell=%s\n' "${shell_name:0:32}" >> "$GITHUB_OUTPUT"

installables=(".#packages.$system.ci-minimal" ".#devShells.$system.ci")

missing=()
for installable in "${installables[@]}"; do
  out=$(nix eval --raw --option allow-import-from-derivation false "$installable.outPath")
  name=${out#/nix/store/}
  # Not `--retry-all-errors`: it asks again for a 404, the answer of a cache
  # that lacks the path. An answer that never comes only costs the build below,
  # which substitutes what the cache holds.
  if curl -fsSI --retry 3 --retry-connrefused "$cache/${name:0:32}.narinfo" >/dev/null; then
    printf '%s is cached: %s\n' "$installable" "$out"
  else
    missing+=("$installable")
  fi
done

if [ "${#missing[@]}" -eq 0 ]; then
  ci_notice "bootstrap $system: the CI tool and its shell are cached; nothing to build"
  exit 0
fi

ci_group "Building ${missing[*]}"
"$here/with-cache.sh" nix build --no-link --print-build-logs "${missing[@]}"
ci_endgroup
