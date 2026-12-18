#!/usr/bin/env bash
# Records P2's workloads: each application run headless (xvfb, lavapipe) with
# the canvas recorder on, its last frame captured by `--debug shot`; each
# recording's font blobs then named rather than held (`p2-replay
# --externalize`), into recordings/NAME.spkrec, and its shot kept beside it
# in shots/ (not committed) as the oracle for the replay; gzipped.
#
#   ./record.sh [NAME…]     # default: every workload below
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
source "$here/../mesa.sh"
VK_DRIVER_FILES=$(rhi_icd lvp); export VK_DRIVER_FILES
# The font bundle this checkout pins (its flake's `sparkles-fonts`), which
# every run reads (`--font-dir`) and every replay finds blobs in.
fonts=$(nix build --no-link --print-out-paths "git+file://$repo?rev=$(git -C "$repo" rev-parse HEAD)#sparkles-fonts")/fonts
export SPARKLES_FONTS_PATH=$fonts
# fontconfig sees the same bundle and nothing else, so faces an application
# discovers (text-lab's specimen fallbacks) are pinned too.
fcdir=$(mktemp -d)
printf '<?xml version="1.0"?>\n<fontconfig><dir>%s</dir><cachedir>%s</cachedir></fontconfig>\n' \
    "$fonts" "$fcdir/cache" > "$fcdir/fonts.conf"
export FONTCONFIG_FILE=$fcdir/fonts.conf
replay=$here/build/p2-replay
[ -x "$replay" ] || { echo "build it first: dub build -c replay" >&2; exit 1; }
mkdir -p "$here/recordings" "$here/shots"
size=(--window-width 110 --window-height 36 --window-system x11 --font-dir "$fonts")

declare -A run
run[gallery-primitives]="$repo/apps/ui-gallery/build/ui-gallery --gui -p 2 ${size[*]}"
run[gallery-decoration]="$repo/apps/ui-gallery/build/ui-gallery --gui -p 8 ${size[*]}"
run[gallery-overlays]="$repo/apps/ui-gallery/build/ui-gallery --gui -p 19 ${size[*]}"
run[gallery-table]="$repo/apps/ui-gallery/build/ui-gallery --gui -p 14 ${size[*]}"
# The terminal draws its shell's output in a scripted `--debug shot` run
# only with its own capture hook, which redraws every frame and captures
# frame 120 (`test_screenshot.png`, in the working directory).
run[terminal]="$repo/apps/terminal/build/sparkles_terminal --window-system x11 --window-width 72 --window-height 22 --font-dir $fonts --debug-take-screenshot-and-exit"
run[text-demos-bubbles]="$repo/apps/text-demos/build/text-demos --page bubbles --no-hud ${size[*]}"
run[text-demos-editorial]="$repo/apps/text-demos/build/text-demos --page editorial --no-hud ${size[*]}"
run[text-demos-richtext]="$repo/apps/text-demos/build/text-demos --page rich --no-hud ${size[*]}"
run[text-lab]="$repo/apps/text-lab/build/text-lab --gui ${size[*]}"

run[text-lab-noloupe]="$repo/apps/text-lab/build/text-lab --gui --no-loupe ${size[*]}"
run[source-view-2]="$repo/apps/hue/build/hue --gui ${size[*]} $repo/libs/base/src/sparkles/base/buffer.d"
run[source-view]="$repo/apps/hue/build/hue --gui ${size[*]} $repo/libs/ui-vulkan/src/sparkles/ui_vulkan/shading.d"
declare -A frames=()

# Not an application: the features none of them reached, on a headless
# canvas (src/synthetic.d); no shot.
record_synthetic() {
    local tmp
    tmp=$(mktemp -d)
    SPARKLES_UI_VULKAN_RECORD=$tmp "$here/build/p2-synthetic" > /dev/null
    "$replay" "$tmp"/*.spkrec --externalize "$here/recordings/synthetic.spkrec" | tail -1
    gzip -9 -f "$here/recordings/synthetic.spkrec"
    rm -rf "$tmp"
}

names=("$@")
[ ${#names[@]} -gt 0 ] || names=(gallery-primitives gallery-decoration gallery-overlays gallery-table terminal
    text-demos-bubbles text-demos-editorial text-demos-richtext text-lab text-lab-noloupe source-view source-view-2 synthetic)
for name in "${names[@]}"; do
    if [ "$name" = synthetic ]; then record_synthetic; continue; fi
    tmp=$(mktemp -d)
    n=${frames[$name]:-4}
    echo "== $name ($n frames)"
    # The terminal's shell is the fixed screen in workloads/.
    if [ "$name" = terminal ]; then
        (cd "$tmp" && SHELL=$here/workloads/term-demo.sh SPARKLES_UI_VULKAN_RECORD=$tmp SPARKLES_UI_VULKAN_RECORD_SKIP=116 \
            timeout 300 xvfb-run -a -s '-screen 0 1600x1000x24' ${run[$name]} > "$tmp/log" 2>&1) \
            || { tail -5 "$tmp/log"; }
        cp "$tmp/test_screenshot.png" "$here/shots/$name.png"
    else
        SPARKLES_UI_VULKAN_RECORD=$tmp \
            timeout 300 xvfb-run -a -s '-screen 0 1600x1000x24' ${run[$name]} \
            --debug "shot=$here/shots/$name.png,frames=$n" > "$tmp/log" 2>&1 || { tail -5 "$tmp/log"; }
    fi
    rec=$(ls "$tmp"/*.spkrec | head -1)
    "$replay" "$rec" --externalize "$here/recordings/$name.spkrec" | tail -1
    gzip -9 -f "$here/recordings/$name.spkrec"
    rm -rf "$tmp"
done
