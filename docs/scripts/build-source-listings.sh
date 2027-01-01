#!/usr/bin/env bash
# Render the repository's source-code listings (+ manifest.json) into
# docs/public/src with `hue site` — link-driven discovery over the docs'
# markdown, mirrored pages, twoslash overlays for .d sources, and the
# manifest the VitePress link rewriting consumes
# (docs/specs/docs/discovery.md, DSC1-DSC4).
#
# Reproducible build artifact, NOT committed to git (see .gitignore). Rebuilt
# automatically before `docs:dev` / `docs:build` (see package.json); regenerate
# by hand with this script (needs Nix on PATH).
#
# DOCS_LISTINGS=plain renders the `.d` listings without their type annotations,
# in seconds rather than minutes. The pages, their routes and the manifest are
# the same either way, and the manifest is all VitePress reads, so CI builds
# the site against plain listings while another job annotates them.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out_rel="docs/public/src"
out="$repo_root/$out_rel"

if ! command -v nix >/dev/null 2>&1; then
    if [ -f "$out/manifest.json" ]; then
        echo "build-source-listings: nix not found; reusing existing $out_rel" >&2
        exit 0
    fi
    echo "build-source-listings: nix not found on PATH and $out_rel is missing;" >&2
    echo "build-source-listings: continuing WITHOUT source listings (links stay plain)." >&2
    exit 0
fi

plain=()
case "${DOCS_LISTINGS:-annotated}" in
    annotated) ;;
    plain) plain=(--no-twoslash) ;;
    *) echo "build-source-listings: DOCS_LISTINGS must be annotated or plain" >&2; exit 1 ;;
esac

echo "build-source-listings: building .#hue, .#twoslash-extract and .#ts-grammars ..." >&2
hue="$(nix build "$repo_root#hue" --no-link --print-out-paths)/bin/hue"
if [ "${#plain[@]}" -eq 0 ]; then
    SPARKLES_TWOSLASH_EXTRACT="$(nix build "$repo_root#twoslash-extract" --no-link --print-out-paths)/bin/twoslash-extract"
    export SPARKLES_TWOSLASH_EXTRACT
fi
SPARKLES_TS_GRAMMAR_PATH="$(nix build "$repo_root#ts-grammars" --no-link --print-out-paths)"
export SPARKLES_TS_GRAMMAR_PATH

# Clean stale pages (a source file may have been removed) then render fresh.
rm -rf "$out"
"$hue" --theme catppuccin-latte site \
    --dark-theme catppuccin-mocha \
    --repo-root "$repo_root" \
    --repo-url "https://github.com/PetarKirov/sparkles/blob/main" \
    ${plain[@]+"${plain[@]}"} \
    --out "$out" >&2
echo "build-source-listings: wrote $(find "$out" -name '*.html' | wc -l) pages to $out_rel" >&2
