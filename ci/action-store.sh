#!/usr/bin/env bash
#
# Share the build graph's action results between CI jobs, through the R2
# binary cache (build-graph BGS14).
#
#   ci/action-store.sh pull <label>   import what earlier runs of <label> built
#   ci/action-store.sh push <label>   export what this job built and reused
#
# <label> names what shares results: a placement, whose shards each record
# their own part (ACTION_SHARD) and all import every part, since a package moves
# between shards as the recorded durations do.
#
# A job records the bundles it imported and one more, of what it built itself,
# so a run that compiles little uploads little. Past `max_bundles` it writes one
# bundle of everything it used, which drops what no longer serves.
#
# A bundle (`ci cache export`) is a store path, so the cache signs it, serves it
# and collects it like any other. It is found through its garbage-collection
# root, `gc-roots/<tree>/actions-<label>-<shard>-<system>`, which anyone can
# read: a pull request from a fork imports too, and only a job with the
# credentials exports.
#
# Nothing here decides what may be reused. An import checks each output against
# its record, and a lookup derives every key from this checkout, so a stale
# bundle only misses. That is also why a failure is reported and never fatal:
# the job then compiles, as it did before there was a bundle.
#
# Environment: see ci/lib/r2.sh, and
#   ACTION_SHARD  which part this job records (default: 1).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=ci/lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=ci/lib/r2.sh
. "$here/lib/r2.sh"

usage='usage: action-store.sh pull|push <label>'
verb=${1:?$usage}
label=${2:?$usage}
shard=${ACTION_SHARD:-1}
shard=${shard%%/*}
work="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/action-store"
mkdir -p "$work"
system=$(nix eval --impure --raw --expr builtins.currentSystem)

max_bundles=12

# The most parts a label can have, and how far back to look for one.
max_shards=8
depth=12

# The trees to look under, nearest first: this checkout's, then a pull
# request's own commits (HEAD^2 of the merge commit GitHub checks out), then
# the base's.
candidate_trees() {
  {
    git rev-parse 'HEAD^{tree}'
    if git rev-parse --verify --quiet 'HEAD^2' >/dev/null; then
      git log --first-parent --max-count="$depth" --format=%T 'HEAD^2' --not 'HEAD^1'
      git log --first-parent --max-count="$depth" --format=%T 'HEAD^1'
    else
      git log --first-parent --max-count="$depth" --format=%T 'HEAD^'
    fi
  } | awk '!seen[$0]++'
}

pull() {
  local tree n found=0
  : > "$work/urls"
  while read -r tree; do
    for n in $(seq "$max_shards"); do
      printf '%s %s\n' "$tree" "$r2_cache_url/gc-roots/$tree/actions-$label-$n-$system" >> "$work/urls"
    done
  done < <(candidate_trees)

  # shellcheck disable=SC2016 # expanded by the inner shell
  # Every root there is, one line per path: `<tree> <store path>`.
  xargs -P 16 -L 1 sh -c 'p=$(curl -fsS --max-time 20 "$1" 2>/dev/null) && printf "$0 %s\n" $p' \
    < "$work/urls" > "$work/roots" || true

  # The nearest two trees that have any: the last run of this pull request may
  # have stopped early, and the base's then fills in the rest.
  : > "$work/paths"
  while read -r tree; do
    grep "^$tree " "$work/roots" | cut -d' ' -f2 >> "$work/paths" || continue
    found=$((found + 1))
    [ "$found" -lt 2 ] || break
  done < <(candidate_trees)
  # Nothing but bundles, whatever a root may say.
  sort -u "$work/paths" | { grep -E '^/nix/store/[0-9a-z]{32}-sparkles-actions$' || true; } > "$work/bundles"

  : > "$work/imported"
  if [ -s "$work/bundles" ]; then
    xargs nix-store --realise < "$work/bundles" > /dev/null \
      || ci_notice "actions: some bundles of $label could not be fetched"
    while read -r path; do
      [ -d "$path" ] || continue
      if ci cache import "$path"; then
        printf '%s\n' "$path" >> "$work/imported"
      else
        ci_notice "actions: could not import $path"
      fi
    done < "$work/bundles"
  else
    printf 'No action results recorded for %s; compiling.\n' "$label"
  fi
}

push() {
  local path since tree bases=()
  if ! r2_configured; then
    printf 'R2 not configured; not recording the results of %s.\n' "$label"
    return 0
  fi
  since=$(cat "$work/since" 2>/dev/null || echo 0)
  rm -rf "$work/bundle"
  : > "$work/root"
  if [ "$(cat "$work/imported" 2>/dev/null | wc -l)" -lt "$max_bundles" ]; then
    while read -r path; do
      bases+=(--base "$path")
      printf '%s\n' "$path" >> "$work/root"
    done < <(cat "$work/imported" 2>/dev/null)
  fi
  # Called on the left of `||`, where `set -e` does nothing: a root must never
  # name a path the cache does not hold.
  ci cache export --since "$since" --out "$work/bundle" ${bases[@]+"${bases[@]}"} || return 1
  # Nothing new: the imported bundles are the whole record.
  if [ -n "$(find "$work/bundle" -name record -print -quit)" ]; then
    path=$(nix --extra-experimental-features nix-command store add --name sparkles-actions "$work/bundle") || return 1
    printf '%s\n' "$path" >> "$work/root"
  fi
  [ -s "$work/root" ] || { printf 'No results to record for %s.\n' "$label"; return 0; }

  local keys
  keys=$(mktemp -d "$work/r2.XXXXXX")
  trap 'rm -rf "$keys"' RETURN
  r2_init "$keys"
  r2_copy --stdin < "$work/root" || return 1
  # Under the pull request's own tree as well as the merge's: the next push
  # merges into another base, and only the former is then in its history.
  for tree in $(git rev-parse 'HEAD^{tree}'; git rev-parse --verify --quiet 'HEAD^2^{tree}' || true); do
    r2_put "gc-roots/$tree/actions-$label-$shard-$system" "$work/root" || return 1
  done
  printf 'Recorded the results of %s, part %s, in %s bundles.\n' "$label" "$shard" "$(wc -l < "$work/root" | tr -d ' ')"
}

case $verb in
  pull)
    pull || ci_notice "actions: no import for $label"
    # What the job uses from here on is what it exports.
    echo $(($(date +%s) + 1)) > "$work/since"
    ;;
  push) push || ci_notice "actions: could not record the results of $label" ;;
  *) ci_die "$usage" ;;
esac
