#!/usr/bin/env bash
# Compiles P2's painter shaders with P1's flags (../../p1-nga-port/shaders/build.sh:
# NoGraphicsAPI's own) and validates them. Needs slangc and spirv-val; outside a
# shell that has slangc:
#   nix shell --inputs-from ../../../../.. nixpkgs#shader-slang -c ./build.sh
# `./build.sh metal` (P4, macOS) writes metallibs to metallib/ instead, with the
# original's Apple flags (slangc -target metal, Xcode's metal -std=metal4.0).
set -euo pipefail
cd "$(dirname "$0")"
include=../../p1-nga-port/shaders/include
target=${1:-spirv}
macos_target=${MACOSX_DEPLOYMENT_TARGET:-26.0}

compile_spirv() { # output source entry stage
    slangc "$2" -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name \
        -entry "$3" -stage "$4" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I "$include" -capability spvDescriptorHeapEXT -o "spv/$1.spv"
    spirv-val --target-env vulkan1.4 --scalar-block-layout "spv/$1.spv"
    echo "spv/$1.spv"
}

xcrun_metal() { env -u DEVELOPER_DIR -u SDKROOT /usr/bin/xcrun -sdk macosx "$@"; }

compile_metal() { # output source entry stage
    local out="metallib/$1.metallib"
    slangc "$2" -target metal -DNOGRAPHICSAPI_METAL \
        -entry "$3" -stage "$4" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I "$include" -o "$out.metal"
    xcrun_metal metal -std=metal4.0 -target "air64-apple-macos$macos_target" -c "$out.metal" -o "$out.air"
    xcrun_metal metallib "$out.air" -o "$out"
    rm -f "$out.air"
    echo "$out"
}

case "$target" in
spirv) mkdir -p spv; compile=compile_spirv ;;
metal) mkdir -p metallib; compile=compile_metal ;;
*) echo "usage: $0 [spirv|metal]" >&2; exit 2 ;;
esac

$compile painter.vert painter.slang vertexMain vertex
$compile painter.frag painter.slang fragmentMain fragment
