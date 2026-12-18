#!/usr/bin/env bash
# P3: build and run the hazard corpus and the measurements on Mesa 26.2.5
# (RADV or lavapipe, chosen with VK_DRIVER_FILES as in P1).
#
#   ./run.sh <radv|lvp> corpus-syncval <address|twin> [N]   corpus under synchronization validation,
#                                                            N iterations per variant (default 3)
#   ./run.sh <radv|lvp> corpus-stress [N]                   corpus without any layer (default 200)
#   ./run.sh <radv|lvp> measure <placement|overhead|layouts> [rounds]
#   ./run.sh <radv|lvp> p1-twin                              P1's tests in twin mode under syncval + GPU-AV
#
# Build types: `-b corpus` is a -debug build (the backend loads the Khronos
# layer when installed and counts its messages); `-b stress` loads no layer.
# Run from a shell that has ldc2, dub and the Vulkan layers (the repository's
# dev shell); heavy builds go through `ci host-run` when it is on PATH.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/../mesa.sh"
case "${1:-}" in
    radv) VK_DRIVER_FILES=$(rhi_icd radv); export VK_DRIVER_FILES ;;
    lvp) VK_DRIVER_FILES=$(rhi_icd lvp); export VK_DRIVER_FILES ;;
    *) sed -n '2,15p' "$0" >&2; exit 2 ;;
esac
what=${2:-}
wrap() { if command -v ci >/dev/null; then ci host-run --mem 6G --name p3 -- "$@"; else "$@"; fi; }
build() { # build type, package dir [dub options]; P3's binary is kept per build type
    (cd "$2" && wrap env SPARKLES_DUB_PASSTHROUGH=1 dub build ${3:-} -b "$1" --compiler=ldc2 --skip-registry=all -q)
    if [ "$2" = . ]; then cp build/p3-sync "build/p3-sync-$1"; fi
}
syncval() {
    export VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation
    export VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1
    export VK_KHRONOS_VALIDATION_REPORT_FLAGS=error,warn,perf
    export VK_KHRONOS_VALIDATION_DEBUG_ACTION=VK_DBG_LAYER_ACTION_IGNORE # the debug messenger reports
}
cd "$here"
case "$what" in
corpus-syncval)
    mode=${3:?address or twin}
    build corpus .
    syncval
    [ "$mode" = twin ] && export NGA_CLASSIC_COMMANDS=1
    exec ./build/p3-sync-corpus corpus --iterations "${4:-3}" --quiet ;;
corpus-stress)
    build stress .
    unset VK_INSTANCE_LAYERS
    exec ./build/p3-sync-stress corpus --iterations "${3:-200}" ;;
measure)
    build stress .
    unset VK_INSTANCE_LAYERS
    exec ./build/p3-sync-stress measure "${3:?placement, overhead or layouts}" --rounds "${4:-30}" ;;
p1-twin)
    build unittest ../p1-nga-port "-c unittest"
    syncval
    export VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1 NGA_CLASSIC_COMMANDS=1
    exec ../p1-nga-port/build/p1-nga-port-test-unittest -t 1 ;;
*) sed -n '2,15p' "$0" >&2; exit 2 ;;
esac
