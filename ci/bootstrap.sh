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
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/bootstrap.XXXXXX")
trap 'rm -rf "$work"' EXIT

"$here/fetch-inputs.sh" fetch "$work/inputs"

# Both are evaluated once: the build below starts from the derivations.
evaluate() {
  nix eval --json --option allow-import-from-derivation false ".#$1" \
    --apply 'drv: { out = drv.outPath; drv = drv.drvPath; }' > "$work/$2"
}
evaluate "packages.$system.ci-minimal" tool &
tool=$!
evaluate "devShells.$system.ci" shell
wait "$tool"

# The shell's hash, which keys what ci/devshell-handoff.sh writes for it.
shell_name=$(jq -r '.out | ltrimstr("/nix/store/")' "$work/shell")
[ -z "${GITHUB_OUTPUT:-}" ] || printf 'devshell=%s\n' "${shell_name:0:32}" >> "$GITHUB_OUTPUT"

missing=()
for target in tool shell; do
  out=$(jq -r .out "$work/$target")
  name=${out#/nix/store/}
  # Not `--retry-all-errors`: it asks again for a 404, the answer of a cache
  # that lacks the path. An answer that never comes only costs the build below,
  # which substitutes what the cache holds.
  if curl -fsSI --retry 3 --retry-connrefused "$cache/${name:0:32}.narinfo" >/dev/null; then
    printf '%s is cached: %s\n' "$target" "$out"
  else
    missing+=("$(jq -r .drv "$work/$target")^out")
  fi
done

# Beside the build, which waits for processors rather than for the network.
"$here/fetch-inputs.sh" push "$work/inputs" > "$work/push.log" 2>&1 &
push=$!

if [ "${#missing[@]}" -eq 0 ]; then
  ci_notice "bootstrap $system: the CI tool and its shell are cached; nothing to build"
else
  ci_group "Building ${missing[*]}"
  "$here/with-cache.sh" nix build --no-link --print-build-logs "${missing[@]}"
  ci_endgroup
fi

# Not fatal: a run that finds an input in no cache fetches it from its source.
wait "$push" || ci_notice "bootstrap $system: could not push the flake inputs"
cat "$work/push.log"
