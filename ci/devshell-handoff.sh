#!/usr/bin/env bash
#
# Write a flake devShell's evaluated environment to a directory, so a job can
# enter the shell without evaluating the flake (pipeline CIP28).
#
#   ci/devshell-handoff.sh <devshell> <directory>
#
# Evaluating the shell fetches every flake input it reads, the forked LLVM's
# source tree among them (206,000 files), which took each Linux job a minute
# and each macOS job four. The bootstrap job evaluates it anyway; the jobs
# after it take its answer, through ci/nix-devshell.sh. The directory holds:
#
#   env.sh  what `nix print-dev-env` printed, its shellHook included
#   direnv  the direnv to activate it with
#   paths   every store path the two name
#   sums    the checksums of the three, so a part of them is not taken for all
#
# With the R2 credentials the paths' closures are copied to the cache and
# rooted there, flake inputs included, which no build pushes. Without them, a job
# that cannot fetch one evaluates the flake as before.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=ci/lib/common.sh
. "$here/lib/common.sh"

shell=${1:?usage: devshell-handoff.sh <devshell> <directory>}
dir=${2:?usage: devshell-handoff.sh <devshell> <directory>}
# Filled beside it and moved into place whole: what is there gets cached.
final=$dir
dir=$final.partial
rm -rf "$dir"
mkdir -p "$dir"

nix print-dev-env ".#$shell" > "$dir/env.sh"
nix build --no-link --print-out-paths --inputs-from . 'nixpkgs#direnv' > "$dir/direnv"

# Everything that looks like a store path, less what is not one (a path cut
# short by a pattern in the script's text). Nix's base 32 has no e, o, t or u,
# and a reference nixpkgs removed reads `eeee…`, which Nix refuses to check.
grep -ohE '/nix/store/[0-9a-df-np-sv-z]{32}-[A-Za-z0-9+._?=-]+' "$dir/env.sh" "$dir/direnv" | sort -u > "$dir/candidates"
xargs nix-store --check-validity --print-invalid < "$dir/candidates" | sort -u > "$dir/invalid"
comm -23 "$dir/candidates" "$dir/invalid" > "$dir/paths"
rm "$dir/candidates" "$dir/invalid"
printf 'The %s shell names %s store paths.\n' "$shell" "$(wc -l < "$dir/paths" | tr -d ' ')"

(cd "$dir" && cksum env.sh direnv paths) > "$dir/sums"

xargs "$here/gc-root.sh" "devshell-$shell" < "$dir/paths"

rm -rf "$final"
mv "$dir" "$final"
