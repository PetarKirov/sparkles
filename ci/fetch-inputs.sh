#!/usr/bin/env bash
#
# Fetch every source an evaluation of the flake may read, all at once.
#
#   ci/fetch-inputs.sh fetch <list>   substitute them, and write their store
#                                     paths to <list>
#   ci/fetch-inputs.sh push <list>    after an evaluation: push those the store
#                                     now holds to the cache, and root them
#
# Nix fetches an input when the evaluation reaches it, one after the other,
# which took 45 s of a Linux bootstrap (run 53184066309). Each is locked by the
# hash of its tree, and that hash alone makes its store path, so they can be
# substituted before anything is evaluated. An input no cache serves is left
# to the evaluation, which fetches it from where the flake says if it reads it,
# and `push` then gives it to the next run.
#
# Shell, not D: it runs before any `ci` exists on the runner (pipeline CPD17).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage='usage: fetch-inputs.sh fetch|push <list>'
list=${2:?$usage}

case ${1:?$usage} in
  fetch)
    # A fixed-output derivation of the same name and hash has the input's path.
    # The pins are this repository's older trees, which nix/packages/ fetches.
    # Left out is what the CI shell does not read: whole trees of nixpkgs would
    # compete for the disk with LLVM's 206,000 files, which start first.
    # shellcheck disable=SC2016 # Nix's interpolation, not the shell's.
    repo=$here/.. nix eval --read-only --impure --json --expr '
      let
        repo = /. + builtins.getEnv "repo";
        read = file: builtins.fromJSON (builtins.readFile (repo + "/${file}"));
        unread = (import (repo + "/nix/flake-exclusions.nix")).excludedFlakeInputs ++ [ "nixpkgs-for-bootstrap" ];
        inputs = removeAttrs (read "flake.lock").nodes unread;
        first = [ "llvm-sparkles" ];
        nodes = map (name: inputs.${name}) first ++ builtins.attrValues (removeAttrs inputs first);
        hashes =
          builtins.filter (hash: hash != null) (
            map (node: node.locked.narHash or null) nodes
            # A pin that names no revision has no hash.
            ++ map (pin: (read "nix/${pin}-pin.json").hash) [ "test-runner" "shader-compile" ]
          );
      in
      map (hash: (derivation {
        name = "source";
        system = "any";
        builder = "none";
        outputHashMode = "recursive";
        outputHash = hash;
      }).outPath) hashes' | jq -r '.[]' | awk '!seen[$0]++' > "$list"
    # What Nix says about a path no cache serves is noise.
    # shellcheck disable=SC2016 # $0 is the inner shell's.
    absent=$(xargs -P 16 -n 1 sh -c 'nix-store --realise "$0" >/dev/null 2>&1 || echo "$0"' < "$list")
    printf 'Flake inputs: %s, of which no cache serves %s.\n' \
      "$(wc -l < "$list" | tr -d ' ')" "$(printf '%s' "$absent" | grep -c . || true)"
    ;;
  push)
    # shellcheck disable=SC2016 # $0 is the inner shell's.
    xargs -n 1 sh -c '[ ! -e "$0" ] || echo "$0"' < "$list" \
      | xargs "$here/gc-root.sh" flake-inputs
    ;;
  *)
    printf '%s\n' "$usage" >&2
    exit 2
    ;;
esac
