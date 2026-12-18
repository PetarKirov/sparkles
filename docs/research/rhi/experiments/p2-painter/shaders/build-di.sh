#!/usr/bin/env bash
# P4a: the painter's shaders for the backend's heap emulation (descriptor
# indexing, NGA_HEAP_EMULATION=1) into spv-di/: build.sh's flags with P1's
# include-di/ ahead of include/, no spvDescriptorHeapEXT, the global set at 0
# (../../p1-nga-port/shaders/build-di.sh).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p spv-di
p1=../../p1-nga-port/shaders

compile() { # output source entry stage
    slangc "$2" -target spirv -profile spirv_1_5 \
        -emit-spirv-directly -fvk-use-entrypoint-name \
        -entry "$3" -stage "$4" \
        -fvk-use-c-layout -matrix-layout-row-major \
        -I . -I "$p1/include-di" -I "$p1/include" -bindless-space-index 0 -o "spv-di/$1"
    spirv-val --target-env vulkan1.3 --scalar-block-layout "spv-di/$1"
    echo "spv-di/$1"
}

compile painter.vert.spv painter.slang vertexMain vertex
compile painter.frag.spv painter.slang fragmentMain fragment
