#!/usr/bin/env bash
# Compiles P3's shaders with P1's flags (../../p1-nga-port/shaders/build.sh, the
# original's CMake flags) and validates each with spirv-val. Needs slangc
# (2026.20, the dev shell's shader-slang) and spirv-val on PATH.
set -euo pipefail
cd "$(dirname "$0")"
p1=../../p1-nga-port/shaders
mkdir -p spv
compile() { # output entry stage
    slangc p3.slang -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name \
        -entry "$2" -stage "$3" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I "$p1/include" \
        -capability spvDescriptorHeapEXT -o "spv/$1"
    spirv-val --target-env vulkan1.4 --scalar-block-layout "spv/$1"
    echo "spv/$1"
}
compile fill.comp.spv fillMain compute
compile copy.comp.spv copyMain compute
compile mark.comp.spv markMain compute
compile sample.comp.spv sampleMain compute
compile mark.vert.spv vertexMain vertex
compile fullscreen.vert.spv fullscreenMain vertex
compile color.frag.spv colorMain fragment
