#!/usr/bin/env bash
# Compiles the P1 shaders with exactly the flags NoGraphicsAPI's CMake uses
# (examples/NoGraphicsAPI_slang.cmake, NoGraphicsAPI_compile_slang):
#
#   shaders/build.sh            SPIR-V (the non-Apple branch) into spv/, each file
#                               validated with spirv-val as that function does.
#                               Needs slangc and spirv-val (the dev shell has both).
#   shaders/build.sh metal      metallibs (the Apple branch, P4) into metallib/:
#                               slangc -target metal, then Xcode's
#                               `metal -std=metal4.0` and `metallib`. Needs slangc
#                               and Xcode with the Metal toolchain; macOS only.
set -euo pipefail
cd "$(dirname "$0")"
target=${1:-spirv}
# The original's CMAKE_OSX_DEPLOYMENT_TARGET for P4's baseline build.
macos_target=${MACOSX_DEPLOYMENT_TARGET:-26.0}

compile_spirv() { # output source entry stage [extra slangc options...]
    local output=$1 source=$2 entry=$3 stage=$4
    shift 4
    slangc "$source" -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name \
        -entry "$entry" -stage "$stage" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I include \
        "$@" -capability spvDescriptorHeapEXT -o "spv/$output.spv"
    spirv-val --target-env vulkan1.4 --scalar-block-layout "spv/$output.spv"
    echo "spv/$output.spv"
}

# Xcode's own xcrun, outside any Nix SDK the dev shell may select.
xcrun_metal() { env -u DEVELOPER_DIR -u SDKROOT /usr/bin/xcrun -sdk macosx "$@"; }

compile_metal() { # output source entry stage [extra slangc options...]
    local output=$1 source=$2 entry=$3 stage=$4
    shift 4
    local out="metallib/$output.metallib"
    slangc "$source" -target metal -DNOGRAPHICSAPI_METAL \
        -entry "$entry" -stage "$stage" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I include \
        "$@" -o "$out.metal"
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

# The original's test shaders (tests/CMakeLists.txt).
$compile render_continuation.vert render_continuation.slang vertexMain vertex
$compile render_continuation.frag render_continuation.slang fragmentMain fragment
$compile root_data.comp root_data.slang computeMain compute
$compile root_data_aligned.comp root_data.slang computeMain compute -DROOT_DATA_ALIGNMENT=16
$compile root_data_generate.comp root_data_generate.slang computeMain compute
$compile shader_abi.comp shader_abi.slang computeMain compute
# P1's benchmark quad, shared by the D and the C++ benchmark.
$compile bench_quad.vert bench_quad.slang vertexMain vertex
$compile bench_quad.frag bench_quad.slang fragmentMain fragment
# The instanced variant: one draw for all quads, as the ui-vulkan canvas batches.
$compile bench_instanced.vert bench_instanced.slang vertexMain vertex
$compile bench_instanced.frag bench_instanced.slang fragmentMain fragment
