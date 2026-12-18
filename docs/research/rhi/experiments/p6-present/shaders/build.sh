#!/usr/bin/env bash
# Compiles P6's shaders with P1's exact slangc and spirv-val flags (see
# ../../p1-nga-port/shaders/build.sh). Needs slangc and spirv-val on PATH.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p spv
p1=../../p1-nga-port/shaders
compile() { # output source entry stage
    slangc "$2" -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name \
        -entry "$3" -stage "$4" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I "$p1/include" \
        -capability spvDescriptorHeapEXT -o "spv/$1"
    spirv-val --target-env vulkan1.4 --scalar-block-layout "spv/$1"
    echo "spv/$1"
}
compile burn.comp.spv burn.slang computeMain compute
